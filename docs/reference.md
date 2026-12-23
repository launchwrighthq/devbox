# devbox reference

The project user's manual: the files a project commits, the rented targets, CI, every
subcommand, the version handshake and the exit codes. `README.md` is the introduction and
the install, and `docs/operating.md` is the manual of the person who runs the hosts.

## The project contract

Four files, and the split between them decides who owns what.

| File | Committed | Owner | Holds |
|---|---|---|---|
| `.devbox/config.env` | yes | the project | how to install, how to verify, how much machine to ask for |
| `.devbox/steps` | yes | the project | the steps of the gate, their order and the files each step reads; see "The steps of a gate" |
| `.devbox/exclude` | yes | the project | what must not reach the workspace, as rsync patterns |
| `.devbox.env` | no, gitignored | the developer | which targets, the gate password, the provider tokens of `devbox rent`, and how long to queue |

### The developer's .devbox.env

```sh
# Targets
DEVBOX_TARGETS=lan1,cloud1,do1
DEVBOX_TARGET_LAN1=203.0.113.10
DEVBOX_TARGET_LAN1_HOSTKEY=SHA256:<printed by ./deploy>
DEVBOX_TARGET_CLOUD1=203.0.113.20:2222
DEVBOX_TARGET_CLOUD1_HOSTKEY=SHA256:<printed by ./deploy>
DEVBOX_TARGET_DO1=203.0.113.30
DEVBOX_TARGET_DO1_HOSTKEY=SHA256:<written by devbox rent up>
DEVBOX_TARGET_DO1_PASSWORD=<written by devbox rent up>
DEVBOX_GATE_PASSWORD=

# Rented
DIGITALOCEAN_TOKEN=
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
lines and the gate password into a checkout's `.devbox.env` (**Deploying a devbox** in `docs/operating.md`). The
file is data, so a value is not shell: write no `export`, and no `$(...)`.

| Key | Holds |
|---|---|
| `DEVBOX_TARGETS` | the targets, deployed and rented VMs, in order, separated by commas: lowercase letters and digits, no spaces |
| `DEVBOX_TARGET_<NAME>` | one per listed target: its address, or `address:port`. The user is always `devbox-gate` |
| `DEVBOX_TARGET_<NAME>_HOSTKEY` | one per listed target: the pin, the SHA256 fingerprint of the host's ed25519 key as `ssh-keygen -lf` prints it, such as `SHA256:` and 43 characters. Copy the line `./deploy` prints |
| `DEVBOX_TARGET_<NAME>_PASSWORD` | optional, one per listed target: the gate password of that target alone. `devbox rent up` writes it for each rented VM. It opens that target only |
| `DEVBOX_GATE_PASSWORD` | the one password of every deployed target; required when a listed target has no `DEVBOX_TARGET_<NAME>_PASSWORD` |
| `RUNPOD_KEY`, `DEVBOX_RUNPOD_*` | the RunPod account key and the pod settings, under **Rented RunPod target** |
| `HCLOUD_TOKEN`, `DEVBOX_HETZNER_*` | the Hetzner project token and the server settings, under **Rented Hetzner target** |
| `DIGITALOCEAN_TOKEN`, `DEVBOX_DIGITALOCEAN_*` | the DigitalOcean team token and the droplet settings, under **Rented DigitalOcean target** |
| `DEVBOX_MAX_QUEUE_WAIT` | the longest queue, in seconds, this developer accepts; 0 or unset is no ceiling |
| `DEVBOX_QUEUE_FULL_ACTION` | `fail`, the default, or `local` |
| `DEVBOX_AFFINITY_GRACE` | how long, in seconds, a run waits on the target that ran this worktree last before it joins the others; default 60, 0 turns it off |
| `DEVBOX_REJOIN_SECONDS` | how often, in seconds, a run with no grant probes again each target it skipped as unreachable or unhealthy; default 30, 0 turns it off. A value that is not a whole number exits 2 |

A target listed without its `DEVBOX_TARGET_<NAME>` or its `DEVBOX_TARGET_<NAME>_HOSTKEY`, a pin
that is not `SHA256:` and 43 characters, and either key for a target the list does not name,
are refused with exit 2. So are `runpod`, `hetzner`, `digitalocean` and `local` as target names:
`runpod` and `local` are words of `--target`, and the other two named rentals before. A value
that names a user, such as `root@host`, is refused too. A file with no `DEVBOX_TARGETS` runs the
gate locally. A missing file runs it locally only as `DEVBOX_LOCAL_GATE` allows, by default in
CI or under `--local`.
`203.0.113.10`, `203.0.113.20` and `203.0.113.30` above are documentation addresses: this file ships inside both packages, and
nothing published names anybody's machine.

**The lines of a rented VM.** `devbox rent up hetzner` or `devbox rent up digitalocean` writes
each VM it makes as a target: its name, such as `hz1` or `do1`, at the end of `DEVBOX_TARGETS`,
its address, its pin and its own password. It writes by rename at mode 0600 and prints no
value. `devbox rent down` removes those lines again (**Renting: devbox rent**). Do not edit them
by hand: the record of the rental names each file that lists the VM.

The client refuses five keys of older releases by name, each with its replacement, and exits 2:

| Key | Repair |
|---|---|
| `DEVBOX_HOST` | use `DEVBOX_TARGETS` and the target lines |
| `DEVBOX_ENABLED` | a file that sets `DEVBOX_TARGETS` is on; remove that key, or the file, to run the gate here |
| `DEVBOX_BACKEND` | run `devbox rent up runpod` to make this checkout's pod, or `devbox verify --target runpod` |
| `DEVBOX_RENT` | remove `DEVBOX_RENT`, and run `devbox rent up <provider>`, which writes the rented targets into this file. A gate never rents |
| `DEVBOX_RUNPOD_SECONDS` | use `DEVBOX_RUNPOD_IDLE_SECONDS` |

### Choosing a target

Before it syncs anything, `devbox verify` sends every target of `DEVBOX_TARGETS` one `probe`, in
parallel, with a 3-second connect timeout. A rented VM that `devbox rent up` listed is a target
like a deployed one, so a gate spreads its runs over the deployed targets and the rented VMs. The answer is one line: the protocol and library fingerprint
for the handshake, the watchdog's health record and its age, and the pool's queue estimate.

A target is **eligible** when it is reachable, healthy, passes the handshake and
`DEVBOX_REQUIRES`, and its queue estimate is not `never`. It need not fit now, and an estimate
over `DEVBOX_MAX_QUEUE_WAIT` is joined too: the estimate is an upper bound, so that queue may
still grant first, and the ceiling ends the wait. **A run waits in the queue of every eligible
target and runs on the first whose pool grants.** MEASURED when the client chose one target and
the choice was final: tickets waited a long time in the queue of a full target, while
another target had most of its CPU idle and one more was nearly empty.

The client takes the first rule that matches:

1. The affinity target, when it is eligible and fits now, or estimates at most
   `DEVBOX_AFFINITY_GRACE` seconds of queuing. The run joins it alone first, and every other
   eligible target after the grace.
2. The first target in `DEVBOX_TARGETS` order that fits now. The run joins every eligible
   target at once.
3. Any other eligible target. The run joins every eligible target at once.
4. A ready pod of this checkout, which `devbox rent up runpod` made. `devbox verify` never rents,
   so with no ready pod this rule does not match. The record alone chooses the pod; one GET then
   reads it, and a pod read gone, stopped or of another release leaves the gate to rule 5 or 6,
   or to the run here of a checkout with no target, with one stderr line. A gone pod's folder is
   removed. A stopped pod keeps its record, because it may still bill.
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
broker restart. MEASURED: hosts crossed their disk collector's trigger in the same minute,
were healthy again minutes later, and every gate started in that window exited 8 at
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
operator the devbox was busy, while every host stood mostly idle and the grant came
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
`DEVBOX_REQUIRES` token skips that target. When it holds for every listed target, the run
exits 5 or 6, as it did with one host, before rule 4 uses a pod, so the operator learns that a
deploy is due. A refused gate password on every target exits 3, and so does a run where no target
answered and nothing else could take the gate. A pool too small for `DEVBOX_MIN_TOKENS` on
every target exits 8 whatever `DEVBOX_QUEUE_FULL_ACTION` says.

**Forcing one target.** `devbox verify --target <name>` and `devbox run --target <name> --
<command>` use that one target: a name from `DEVBOX_TARGETS`, a rented VM's name such as `do1`
included, or `runpod`. On a listed target the probe still runs, so the handshake, the health
and the queue still apply, and the unreachable cache is not read. No affinity, no grace and no
pod applies, and the run joins that one target. `runpod` uses this checkout's ready pod, and
with no ready pod exits 2 and names `devbox rent up runpod`: a gate never rents. `hetzner` and
`digitalocean` are unknown targets. `devbox compare --target <name>` runs its remote gate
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

A rented VM has a password of its own, `DEVBOX_TARGET_<NAME>_PASSWORD`, which `devbox rent up`
makes for that VM alone and writes beside its target lines. The client uses it for that target
in place of `DEVBOX_GATE_PASSWORD`, so the fleet's password never goes to a provider, which
stores the user data that carries a VM's password. It reaches ssh the same way, through the
environment of ssh and `SSH_ASKPASS`, never an argument.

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
| `DEVBOX_VITEST_MAIN_FILES` | no | patterns of the files that the main vitest process of every vitest step loads by a path the config computes, such as `**/tests/vitest.plugins.mts`; the client reads them as it reads the config (see "Lock file edits" below). Unset, no extra files |
| `DEVBOX_DIGEST_RULES` | no | which fields of a JSON or TOML file a test can see, such as `package.json:+scripts`; see "Digest rules" below. Unset, the default rules of `package.json` and `pyproject.toml` |
| `DEVBOX_LOCAL_GATE` | no | with no `.devbox.env`: `ci`, the default since 4.0, runs the gate on this machine only with `CI` set or `--local`, `always` runs it here, the default before 4.0, `never` exits 2 |
| `DEVBOX_GIT_OBJECTS` | no | the git objects a workspace receives: `none`, the default since 4.16, sends none, so `git ls-files` and `git rev-parse HEAD` work and a command that reads an object fails; `head` sends one pack of the current commit and its tree, for `git status`, `git diff`, `git archive HEAD` and `git rev-parse HEAD:<dir>`. No value sends the history. See "Git in a workspace" below |
| `DEVBOX_ENVIRONMENT` | no | a command run in the same shell before every other one, to export test-service settings |
| `DEVBOX_PROVISION` | no | a command RunPod runs as root before setup, to install system packages |
| `DEVBOX_REQUIRES` | no | what the image must carry; see below |
| `DEVBOX_FORWARD_ENV` | no | names of switches carried from the laptop to the gate |
| `DEVBOX_SERVICES` | no | the services the gate needs, separated by spaces: some of `postgres redis rabbitmq minio`; see "Services" below |
| `DEVBOX_SERVICE_ENV` | no | `<name>=<VARIABLE>` pairs, separated by spaces: the variable a service's value is exported under, when the default name does not suit |
| `DEVBOX_WORKER_MEMORY` | no | the memory one test worker needs, `1536M` by default, a whole number with `K`, `M` or `G`; it caps the worker count of a `runner=` step |
| `DEVBOX_STEP_MEMORY` | no | the memory a step without a runner reserves while it runs, `2G` by default, in the same form; only the committed file sets it (see "Memory" under Workers) |
| `DEVBOX_RUNPOD_IMAGE` | no | deprecated and ignored: a RunPod pod runs the release's workspace image. A file that sets it still parses, and the run prints one line that names the key and devbox 5.0.0, which removes it; see **Rented RunPod target** |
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
verify` then exits 10. MEASURED: test processes spun at 100% of one core in an endless loop,
and nothing bounded how long a gate ran. A rented target does not read
the key. The limit counts from `go`, the moment the gate starts, and never includes the sync
and the setup, which the host bounds with its own `DEVBOX_HOLD_PREP_SECONDS`.

`DEVBOX_LANES` is how many runs of one worktree may run at once on one target. Each lane is a
full workspace with its own container, volumes, Postgres role and lock. MEASURED with one
workspace per worktree: several runs started from one worktree at once, and all but one waited
on one host's lock for a long time while most of that host's CPU stood idle. A run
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

`DEVBOX_SETUP_INPUTS`, `DEVBOX_SETUP_OUTPUTS`, `DEVBOX_SHARED_INPUTS` and
`DEVBOX_VITEST_MAIN_FILES` are paths relative to the checkout root, separated by spaces, with no
`..`, no leading `/` or `-`, and only letters, digits and `. _ + @ / -`. A `DEVBOX_SETUP_OUTPUTS`
path may also start with `~/`. A `DEVBOX_VITEST_MAIN_FILES` path is a pattern and may also hold
`*`, which matches within one folder. A `**` part matches any number of folders, none included.
A pattern that matches no file is no error. All four,
`DEVBOX_DIGEST_RULES` and `DEVBOX_LOCAL_GATE`, come from the committed file alone: an exported `DEVBOX_SETUP_INPUTS` would
skip a setup the lock files say must run, an exported `DEVBOX_SETUP_OUTPUTS` would let a CI cache
restore a setup key without the outputs, an exported `DEVBOX_VITEST_MAIN_FILES` would select by
trace a step whose main process loads a changed package, an exported `DEVBOX_DIGEST_RULES` would
carry a test over an edit that the project counts, and an exported
`DEVBOX_LOCAL_GATE` would run a gate on a laptop the project refused. `DEVBOX_GIT_OBJECTS` comes
from the committed file alone too. `DEVBOX_RERUN` may also
come from the environment, which wins over the file.

**Git in a workspace.** A workspace gets git's index, `HEAD`, the refs and the config of the
checkout, and an empty `objects/` folder, so git there knows the branch, the commit and the
tracked files. It gets no history: release 4.15 and earlier sent every git object, which for one
project was many GB on the first gate of each new worktree. With `DEVBOX_GIT_OBJECTS=head` the
client builds one pack of the current commit and its tree, once per commit, in `<git common
dir>/devbox/git-objects/`, and sends it. `git log` past the current commit fails in either case.
A test that reads the history of the project's own commits, such as a check of every commit's
author, belongs in the land step or in CI, where the history is.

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
       [memory=<size>] [workers=<n>] [cgroup=nested] [rerun=always] [retry=1] -- <command>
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
| `workers` | none | the least number of workers the step starts with, 1 to 9999. Needs `runner`. See "workers=" under Workers. It is not part of the step's key |
| `cgroup` | none | `nested`: the step's processes run in a cgroup at depth 2 or more. See "cgroup=nested" below. It is part of the step's key |
| `rerun` | none | `always`: the step runs in full whatever `DEVBOX_RERUN` says |
| `retry` | 0 | `1`: after the step's first pass, its failed test files run once more, without the other files. `0` is no retry, and any other value exits 2. Needs `runner`. See "retry=1" below. It is not part of the step's key |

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

**retry=1.** When the command of the step ends with code 1 and its ledger names each failure, the
runner starts the command once more with the failed test files alone, all in one command. A file
that passes there is flaky. The step is green when every failed file passes, and red with the
files that failed twice when one does not. The record names each flaky file, and the gate prints
`devbox: flaky <step> <path>` before its verdict. A flaky file keeps no pass, and its step neither,
so the next gate runs that file again and no other file of the step.

These failures get no retry, because the failed files do not explain them: a code other than 1, no
named file, a file that still ran at the end, an error outside every test, a file that could not be
collected, and a run that stopped early (`bail`, `-x` or `--maxfail`). A retry works on a target,
with `--local`, in a shard and in a resumed gate, for both runners. A gate that resumes after a
failure counts the rerun of a failed file as its retry. A gate on a rented RunPod pod keeps no
ledger, so it has no retry. `devbox flaky` lists the flaky files of the records.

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
  does not run. So does a step whose inputs hold the content of a stored pass of any live branch
  ("The pass store" below). When every step carries, `devbox verify` prints green and asks no
  host;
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
`--file` and `--failed` run a part of a step's test files. Its step line then has the mode `shard`,
so the step does not carry from it. The pass of each test file counts for later selections, and a
file that failed in the newest full result of its step still runs in the next gate.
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
under `node_modules/` or `.venv/`. Until the new map exists, the plan reads the newest map of
the step under the same config, step line and forwarded values ("Lock file edits" below), and
the first gate writes the new map and leaves that one as it was. A lock file edit that only bumps the devbox client keeps the
map of a runner step too, while the setup still runs again. A bump also rewrites the pin in
`package.json` or `pyproject.toml`, which test files read, so selection compares those files by a
digest that leaves the client's entry out ("Digest rules" below). MEASURED: after a client bump
every vitest test file read `package.json`, and selection picked every test file with the reason
`read package.json`. The client's entries in a lock file
are found by its name, `@launchwrighthq/devbox-client` or `devbox-client`: in
`package-lock.json` its spec line and its `node_modules/` entry, in `pnpm-lock.yaml` and
`yarn.lock` each key that names it with the lines under it, and in `uv.lock` its `[[package]]`
block and each `{ name = "devbox-client", ... }` entry. MEASURED: a project pins the client in
`package.json` or `pyproject.toml`, so each client release it adopts rewrites its lock file, and
every worktree that merged a bump ran every test file of every runner step in full. A map that
client 4.3.0 or older wrote under a lock file that names the client sits under another context, so the first gate of a newer client starts one new
map for each runner step. Each step keeps its 8 newest
maps. A map named `<step>.map`, which an older client writes, is never read or changed.
Only a complete gate updates the maps. A map that cannot be read runs its step in full, with one
warning line.

**Digest rules.** Almost every test process reads the root `package.json`, so a new entry of
`scripts` once selected every test file. Selection therefore compares a file that a rule covers by
a digest: the sha256 of the fields that count, in the order of the file. White space, comments and
the devbox client's own entry never count. The default rules:

| File, at any depth | What counts |
|---|---|
| `package.json` | `dependencies`, `devDependencies`, `peerDependencies`, `optionalDependencies`, `type`, `exports`, `imports`, `main`, `module`, `types`, `typings`, `typesVersions`, `engines`, `packageManager`, `pnpm`, `workspaces`, `name` and `version` |
| `pyproject.toml` | every table but `tool`, of which `tool.pytest` and `tool.uv` count, and but `project.scripts` and `project.description` |

`DEVBOX_DIGEST_RULES` holds more rules, separated by spaces, each `<pattern>:<fields>`:

```
DEVBOX_DIGEST_RULES="package.json:+scripts pyproject.toml:+tool.coverage data/*.json:-stamp"
```

- The pattern ends in `.json` or `.toml`. Without a `/` it is a file name at any depth, `./` names
  the file at the root alone, and `*` stands for any text.
- `+scripts` adds a field to the rule the file has, and `-stamp` takes one out. A file with no
  default starts with every field. Names with no sign replace the rule: only those fields count.
- A dot goes one level down, as in `tool.pytest`. The longest name that holds a field decides, and
  of two equal ones the later. A key that holds a dot itself cannot be named, so name its parent.
- `<pattern>:*` counts the whole file. Write it for a file whose text the tests read, such as a
  test of the scripts in `package.json`.

The whole file counts when the client cannot read it, such as a JSON file with comments or an
escaped key. It also counts for a step whose `inputs=` names the file: its path, or a pattern whose
last part is more than `*`. A folder in `inputs=` names no file. A rule applies to the test files
of a runner step and to the runner configuration. A step with no runner counts the whole file,
because its command may be a script of `package.json`, or a tool that reads its own table of
`pyproject.toml`. The one exception is a learned step whose command is a single `tsc`, also behind
`pnpm exec` or `npx`: it reads no script, so the digest is in its key.

A complete gate keeps the digests as `<run-id>.unpinned` beside its record. A file is unchanged
when its real hash or its digest equals that of the pass, so a client with other rules still reads
the pass of an unchanged file. The setup key and the sync
keep the real hash.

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
| `flaky` | it passed only on the retry of the step's newest result |
| `unfinished` | it was still running when the step's newest result ended |
| `lock <package>` | a lock file entry of a package it read, or of a Python distribution it imported, changed since its last pass, or the entry of one that it depends on |
| `lock <lock file>` | that lock file changed since its last pass, and it read under `node_modules/` or `.venv/` with no package named |
| `named` | `--file` named it |
| `new` | it matches the runner's name rule under the step's `dir=` and no map holds it: `test_*.py` and `*_test.py` for pytest, `*.test.*` and `*.spec.*` with a script extension for vitest |
| `no trace` | it has never passed, or its last pass is in no record and no stored pass |
| `partial` | its trace may miss reads, for a reason under "What makes a test file partial", so a change of its step's inputs or of a lock file since its last pass runs it |
| `read <path>` | a file it read differs, or a directory it listed holds other entries |

A test file with one of these reasons still carries when its current content matches a stored pass
of any live branch ("The pass store" below). `failed`, `unfinished` and `flaky` always run.

The client passes exactly those files to the runner, in path order. A file every test reads,
such as `package.json` or a root `conftest.py`, is in every file's reads, so a change to it
selects every file. A change to the runner's own configuration runs the step in full, so the
runner decides what it collects: `pytest.ini`, `.pytest.ini`, `pyproject.toml`, `tox.ini` or
`setup.cfg` for pytest, `vitest.config.*`, `vite.config.*` or `vitest.workspace.*` for vitest,
in the step's `dir=` or a folder above it. The client compares them with the step's last full
run, and for a narrow with the record it narrows by. An edit of a field that no digest rule
counts is no change. MEASURED: a project took a folder out of its pytest `testpaths`, the selection still
passed that folder's test files by path, pytest loaded their `conftest.py` anyway, and the step
died at load. A full run that passes with a complete trace removes from the map every test
file it did not run, because its runner no longer collects it. A map an older client wrote kept
such a file, and the plan reads the same rule off it: a test file of the map that existed at the
step's last full run, which passed, and that the run neither recorded nor gave a newer result,
reaches no selection, narrow or test line of the step, so a resume never passes it by path. The client never runs
`vitest related`, whose "No test files found" exits 0.
A runner step runs every test file instead when its map is missing, when its map was traced
under another config, trace format, step line or forwarded value, when a lock file change cannot
be mapped to packages, when the main process of a vitest step can load a changed package or the
client cannot read what it loads, or when its newest result failed with no failed and no unfinished file
named, or failed with another code than 1 and left no file running. A rerun of a red step with
no change therefore runs its failed and unfinished files alone. MEASURED: a rerun of a red step
with no change ran partial test files beside its failed file, and the partial files had passed in
the red run.

**The pass store.** A map keeps one pass per test file, the last one of any worktree. The store in
`<git common dir>/devbox/passes/` keeps the newest clean pass of each test file and each step for
every branch, with the content that pass read. Every worktree of the clone shares it. MEASURED:
after a gate of another branch, each test file that branch had changed a read of ran again here.

- A test file carries when the content of each path it read, the entries of each folder it listed
  and its own content equal those of a stored pass, on the same config, step line, forwarded values,
  trace format and runner configuration. A pass with a partial trace also needs every input of the
  step the same. A lock file change is judged as "Lock file edits" says.
- A step carries when its inputs, `DEVBOX_SHARED_INPUTS`, the client version and that same config
  equal those of a stored pass of the step.
- A pass holds the content it needs, so it stays when its record goes past the 200 newest.
- Only a clean pass is stored. A test file that fails takes away the pass its content matched, and
  the failed files of a branch's newest result run again there, whatever another branch passed.
- Two branches with one content share one entry. The passes of a deleted branch go at the next
  gate. A detached HEAD keeps one set of passes for its worktree, whatever commit it is on, and the
  set goes with the worktree.
- `--full`, `rerun=always` and `DEVBOX_RERUN=full` read no stored pass, and store the new ones.
- With `CI` set, nothing reads or writes the store. No target keeps a copy.

`names` holds each path once, `trees` each content line once with one line of id ranges per gate,
`steps/<step>` the passes, and `branches/<id>` which of them one branch holds. A gate writes the
files by rename under the lock `<git common dir>/devbox/passes.lock`. It takes over the lock of a
process that is gone, and after 60 s it leaves the store as it was, with one line. A file the
client cannot read is renamed `<name>.bad` with one line on stderr, and the plan goes without it.
Remove the folder to drop every stored pass.

`devbox why <step> [<test file>]` prints the plan of the step, then its nearest stored pass or that
of the test file, and each path whose content differs:

```
unit  select 1 files  selected 1 of 212 test files
nearest pass of tests/test_a.py in step unit: branch main, run 0123456789abcdef.4242, target lan1, stored 2026-01-15 10:12
  reason read, paths that differ: 1
  changed  src/a.py
```

**Lock file edits.** A read of vitest's module cache, `node_modules/.vitest-cache/`, is no read of
an installed package. The trace names the package of each read under `node_modules/`: the
folder after the last `node_modules`, `@scope/name` for a scoped one, so a pnpm store path
names its package too. A pytest trace names the distribution of each read under `.venv/`, as
"Python distributions" below says. A complete gate keeps a gzip copy of each
`package-lock.json`, `pnpm-lock.yaml`, `yarn.lock` and `uv.lock` of its tree in
`<git common dir>/devbox/locks/`, after its maps name its passes. It keeps every copy that a
pass of a map of any step names, and removes the others. Past 64 copies it removes the
oldest, never one of its own tree. MEASURED: a bound of the 16 newest copies removed copies that
passes still named, and the next lock file edit ran those steps in full. When a lock file
changed since a test file's last pass, the client compares the copy that pass read with this
tree, with the devbox client's own entries left out:

- `package-lock.json`: the entries of `"packages"` under `node_modules/`, by key. A change of
  `"lockfileVersion"` cannot be mapped. The root and workspace entries describe the repository.
- `pnpm-lock.yaml`, `lockfileVersion` 6 and later: the entries of `packages:` and `snapshots:`,
  by key, and the dependency entries of each importer. A key or version is compared without its
  peer suffix, such as `(react@18.3.1)`, because a snapshot lists each resolved peer among its
  dependencies. A change of any other section, such as
  `settings:` or `overrides:`, or of another line of an importer, cannot be mapped. Nor can a
  `lockfileVersion` below 6, whose keys join the peers to the version with `_`.
- `uv.lock`: the `[[package]]` blocks, by name. A changed line of the header, such as
  `requires-python`, a changed `source` and a new registry cannot be mapped. A block of this
  repository, with an `editable`, `virtual` or `directory` source, counts by its dependency lines.
- `yarn.lock`, a setup input of `DEVBOX_SETUP_INPUTS` that is no lock file, a lock file added or
  removed, and a pass whose copy is gone cannot be mapped.

A changed package selects each test file that read it or a package that depends on it, through
the dependencies the lock file lists, peer dependencies included. A package named `@types/...`
holds type declarations, which no test loads, so a change of one selects the test files that
read it and none through the packages that depend on it. A vitest step's own `vitest` package
counts for every test file, and so do the distributions that a pytest step's own process imports.

**Python distributions.** The pytest process reads the `.dist-info` folder of every installed
distribution for its entry points before any test file, and a test that asks `importlib.metadata`
for all of them does the same. Such a scan of a folder counts for no distribution. What counts for
a test file:

- an import of a module of the distribution, by the test, by repository code it loads or by
  another library, also when the module was in memory already;
- a read of a file of the distribution, and a question for its metadata by name;
- an import that found no module, `lock uv.lock`: a new distribution could answer it, so any added
  or removed one selects the file.

What the step's own process imports before the first test file counts for every test file: pytest,
its loaded plugins, and each distribution that they depend on. A new distribution that depends on
`pytest`, or that is one of a few known plugins that do not declare it, selects every test file,
because pytest would load it.

Three limits. A new plugin that neither declares `pytest` nor is a known one selects no file by
itself. A library that looks for an optional module and goes on without it is matched by the name
of that module alone. A trace that an older client wrote names no distribution, so the first
`uv.lock` change after an upgrade selects every test file that read under `.venv/`.

The main vitest process loads the config, its plugins, the reporters and the `globalSetup` files,
and no trace holds those reads. So for a vitest step, the client reads these files on the laptop
from the synced tree, at plan time:

- the config file: the `--config` or `-c` value of the step's command, else the first
  `vitest.config.*` or `vite.config.*` in the step's folder or the nearest folder above it, as
  vitest searches, and a `vitest.workspace.*` there;
- each file of the checkout that a pattern of `DEVBOX_VITEST_MAIN_FILES` matches, for every
  vitest step;
- each local file that one of them imports, each `globalSetup` file that the config names, and a
  `--reporter` file of the command;
- the files of a package of this repository that one of them imports by name, through the
  package's `"exports"` or `"main"`;
- with a `projects:` or `workspace:` key, every `vitest.config.*` and `vite.config.*` under the
  folder of the file that holds the key.

A package that a bare import of those files names (`import ... from 'x'`, `import('x')`,
`require('x')`, with a scope and a subpath cut to the package name), or that a `--reporter` or
`--config` value names, is one the main process can load. So is `@vitest/coverage-*` when the
command or one of those files names coverage. A changed package that the main process can load,
other than `vitest` and an `@types/...` package, runs the step in full, with the reason
`a changed package that the vitest main process loads: <name>`. Every other changed package
selects by trace. When a file of that list cannot be read, or a local import names no file of the
checkout, the step runs in full with the reason
`the client cannot read what the vitest main process loads: <why>`. A file that the main process
loads by a computed path, such as `import(name)`, is not in the list unless a pattern of
`DEVBOX_VITEST_MAIN_FILES` matches it. A preset that loads `<package>/tests/vitest.plugins.mts` of
each workspace package that way needs `DEVBOX_VITEST_MAIN_FILES="**/tests/vitest.plugins.mts"`.
Without it, a change of a vite plugin that only those files import selects by trace. MEASURED: a rule that ran a
vitest step in full for every changed direct dependency that no test of the step read ran it for
a package that only another step's tests read, and for an eslint plugin that a transitive bump
reached.

A change that cannot be mapped runs the step in full, and `--plan` says why after
`a lock file change the client cannot map to packages`. The setup still runs again on every lock
file edit. A pass that a client before this rule recorded read any package, so the first lock
file edit after the upgrade runs each test file that read under `node_modules/` or `.venv/`.
MEASURED: a one-entry `package-lock.json` edit, one dev dependency moved from one git tag to
another, ran the whole suite in full again.

**What makes a test file partial.** A `worker_threads` Worker that a vitest test starts records
its reads for that test file. So does a `node` child that the test starts with `spawn`,
`execFile` or `fork`. The hook loads in each one through `NODE_OPTIONS`, which the start adds
again when a test setup removed it, and confirms at once that it loaded. So the test file stays
complete. The same holds for the children of that child, and:

- `npm`, `npx`, `pnpm` and `corepack`, when the program is their node script;
- `sh -c` of one plain `node` command, where simple quotes, a leading `exec` and `NAME=value` words
  are allowed. When the shell forks to start it, Linux alone can prove the parent;
- a shell script whose only work is to start one node program, in the forms that pnpm and npm write
  to `node_modules/.bin`, or `exec node <file> "$@"`. The script file is a read of the test file too.

Such a child also records the files that its modules resolve through, with their `package.json`
files. That needs Node 22.15 or later, and an older one makes the test file partial. A test file
is still partial when:

- it starts a Worker with `eval: true` or `env: SHARE_ENV`, or a child through a shell command that
  clears `NODE_OPTIONS`, because no hook confirms there;
- a node child gives no sign that the hook loaded, runs with an option that loads code the hook
  does not see, such as `--require`, `--loader` or `--env-file`, loads a native addon, or registers
  a module loader of another thread with `module.register`, as `tsx` does before Node 22.15. A loader
  in a `data:` URL that imports nothing marks nothing partial;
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
program under `node_modules/` or `.venv/` stays partial, because it can read repository files where
no trace sees them. esbuild's service binary is judged by each request: a `transform` carries its
text and marks nothing partial, and a `build` makes the test file that sends it partial.

A partial file runs whenever an input of its step changed since its last pass, or a lock file
changed under a step that read under `node_modules/` or `.venv/`, whatever its own reads hold.
The inputs are the step's learned inputs, its test files and `DEVBOX_SHARED_INPUTS`, with the
devbox client pin left out. Its own reads still count among the step's inputs, so an edit that
no test of the step read carries the step.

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
step only a few workers, and that step kept them long after the short steps ended, because
vitest and pytest-xdist never add a worker to a run. A runner step that does not fit first
shrinks its workers to the count that fits. A step that cannot fit waits for a running step to end, and the first time
one waits a line says `<n> steps wait for memory: <free> of <budget> free, <name> needs <size>`.
When no step runs, the next ready step starts whatever its size, so a large reservation never
stalls a gate. Each start line names the reservation, as `lint started, reserving 2.0G`. A
machine whose memory cannot be read holds no step by memory. A reservation is an estimate the
project states, never a limit: the kernel enforces only the workspace limit. MEASURED: a gate
whose grant matched the host's cores started one runner step per token beside the steps without
a runner, in one workspace, and many of its steps timed out on memory reclaim while
most of the host's cores stood idle (`docs/specs/2026-11-16-step-memory-budget-design.md`).

**workers=.** A runner step with `workers=<n>` starts only when `<n>` workers fit. The grant
tokens less the workers of the running runner steps must hold `<n>`, and the memory budget less
the running reservations must hold `<n>` times its worker memory. Until then it waits, and the
first time it waits one line says
`<name> waits for <n> workers: <free> of <grant> tokens free, <free> of <budget> memory free`.
While it waits, no ready runner step after it starts, so the tokens and the memory that free
collect for it. A step without a runner still starts when its reservation fits in the budget less
the running reservations and less the `<n>` workers' memory of the waiting step. A runner step
that already runs keeps running, its next wave included. It then starts with its fair share or `<n>`, whichever is more, and a later wave never gets fewer
than `<n>` either. `<n>` is capped by the grant and by the number of files the step runs, so a
grant of fewer than `<n>` tokens gives the step the whole grant. The ready runner steps with
`workers=` start before the other runner steps, in plan order. When no step runs, the step starts
at once, and the memory budget never takes it below `<n>` workers. A step without `workers=`
keeps the rules above. MEASURED: the longest runner step of a gate became ready while other
runner steps ran, got a fair share of one worker, and ran on that one worker as the critical
path of the gate, far longer than on the whole grant. Many runner steps waited in that gate, so
without the hold each token that freed would go to the next short step, and the step with
`workers=` would start only near the end of the queue.

**Files, never excludes.** The client never passes `--exclude`. A selected or narrowed step runs
its list of files. A resumed step runs its test files less those whose last ledger record is
`pass`, as file arguments. It runs every test file that failed or was still running in its own
ledger, and every file of a step it never started, and it never reads another branch's record to
decide what it owes. A step that failed in the stopped run is never counted as passed on the
resume. A test file that passed before the stop has no trace. When it or a path it read differs
from its last pass, its reads are unknown, so the next gate runs it once more. A fresh gate narrows a `narrow=failed` step only by the newest complete record of the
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
over that cap, and its `npx vitest run` exited 249 within seconds and printed nothing. When the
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
with a few workers kept them long after the steps that held the memory ended. Such a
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
output. With several, the log of each failed step, and of each step with a flaky file, follows the
summary. The runner sends each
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

**An edit during a gate.** A gate on a target runs the files the sync sent, and its results are
stored for that content. The client hashes the files again after the sync. When one differs from
the plan, or was written since the sync began, it plans the new content and syncs again, at most
three times. A tree that still changes runs as synced and stores nothing. So does a gate whose
`.devbox/config.env` or `.devbox/steps` changed in that window. An edit after the sync changes no
result: the gate's record is complete and carries, and the next gate runs only what read the edited
files. When every step passed, the last line is this one, and the gate exits 0:

```
devbox: incomplete (run <run-id> passed on the files it synced, and <n> of them changed while it ran)
```

A gate with `--local` reads the live tree. There each step and test file that read an edited path
keeps no pass, and every other one does. When a step that ran read one, the record does not carry,
and the last line is:

```
devbox: incomplete (run <run-id> does not carry: files changed while it ran)
```

Neither result describes the files on disk, so a caller that reads the output takes only
`devbox: green (` as a pass. A caller that reads the exit code sets `DEVBOX_STRICT_TREE=1`, and
the same gate exits 13 (**Exit codes**).

A step that reads
pass while a test file of it failed makes the verdict red, as
`devbox: red (test passed with 2 failed files)`. `--failed-steps` names that step, and
`devbox verify` exits 1.

Each failed test file of the record has one line before the verdict, `devbox: failed <step>
<path> <seconds>s`, with `-` for a file whose seconds the record lacks. A test file whose every
test skipped ended, so it has no line in the record and is never read as still running; a
resume runs it again.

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
gate, and one whose verdict says that it does not carry, writes `complete 0` and the verdict's
reason in a `reason` line, and no step carries from its record. A step's mode is `full`, `narrowed`,
`selected` or `shard`. `selected` is also the mode of a step that carried because no test read
a changed file. A shard ran a part of its step by design, so nothing ever carries, narrows or selects from it.

The record also says why each step ran. These lines follow the `step` and `file` lines:

| Line | Fields |
|---|---|
| `plan` | the step, then `carried`, `selected`, `narrowed` or `full`, the reason, and the first input that differs, or `none` |
| `why` | the step, a selected test file, its reason, and the path that selected it, or `-` |
| `tree` | the sha256 of the hashed file list, equal for two gates of one content |
| `edited` | the count of the files that changed after the sync, only when there are any |

The reason of a `selected` or `narrowed` step counts its files by reason, as
`changed=2,read=10`. A `why` line has the reasons of `--plan`, with `no-trace` for `no trace`, and
`runner-config`. The reasons of the other plans:

| Reason | When |
|---|---|
| `pass`, `stored-pass`, `no-change`, `empty-shard` | carried: a record's pass, a stored pass, no test read a changed file, or a shard with no file |
| `flag`, `always` | `DEVBOX_RERUN=full` or its flags, or `rerun=always` |
| `no-pass`, `no-map` | the step has no earlier pass, or its map is absent or cannot be read |
| `step-line`, `config`, `client-version`, `forward`, `setup` | that part of the key differs from the nearest pass |
| `runner-config` | the runner's own configuration changed |
| `lock-unmapped`, `main-process-package` | a lock file change with no package, or one the main vitest process can load |
| `failed`, `crash` | the newest result failed, for a runner step with no failed file named |
| `inputs`, `shared-inputs`, `inputs-all` | an input changed, a shared input changed, or a step with no learned inputs saw any change |

`devbox waste [--days <n>] [--step <name>]` sums the step-seconds of the records of the last `<n>`
days, 7 without the option, over every worktree. It prints one line per plan and reason, per plan
and per step, the largest first, with the seconds, the share and the count of gates. A step of a
record with no `plan` line counts as `unknown`. Then it prints each gate that ran a step again on
the content an earlier gate had run it on, with the seconds of those steps. Only the 200 newest
records exist, and a line says when they do not reach back the whole period. `--json` prints the
same as one object: `days`, `since`, `oldest_record`, `gates`, `seconds`, `full_test_seconds`,
`steps`, `plans`, `reasons`, `rerun_seconds` and `reruns`.

A `file` line of a flaky test file has the state `flaky` and one more field, `fail`, the result of
its first pass.

`devbox flaky [--days <n> | --run <run-id>] [--json]` lists the flaky test files of the records of
the last `<n>` days, 7 without the option, or of one run, with the count of each.

**The reach of a path.** `devbox reach <path>...` prints how many test files of each runner step
read a path, from the newest map of each step:

```
6 lib/all.txt  web 4  api 2
```

A path that the step's own process read counts for every test file of the step. A folder counts the
test files that listed it. `--branch <name>` counts only the passes that branch wrote, from the pass
store. With no map the command exits 1 with
`no devbox test map under <dir>: run the gate once`.

`devbox reach --hubs [--step <name>]` prints for each step the median count of paths per test file,
its hubs, and its test files by the paths they read. A hub is a path that more than half of the
test files of the step read, and at least two of them. No setup folder is a hub.

`devbox reach --hubs --save` writes the count of test files and the hubs of each step to
`.devbox/reach.json`, a file to commit. `devbox reach --hubs --check` compares the newest maps with
it. It is red for two reasons:

- a saved hub has more readers, and gained more of them than the step gained test files;
- a path that is not saved is a hub now.

A step with no map or no saved entry is green, with one line that names it. When the checkout holds
`.devbox/reach.json`, a full `devbox verify` runs this check after it writes the maps, as the step
`reach-budget` of its record and verdict. A red one exits 1. The gate keeps the hubs it read as
`<run-id>.reach` beside its record. A later gate that carries a step from that run reads them there,
because the newest map can hold the reads of other content, such as those of an edit since taken
back. With no such file it reads the newest map. `--plan` never runs the check, a gate with `--step`,
`--file` or `--failed` skips it, and a gate with `CI` set, or with no map, skips it with one line. A
project step may not have that name while the file exists.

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
line, then its unfinished test files, those that still ran when the gate ended, each with the
suffix ` (unfinished)`. A failed file line is the path alone, as before, and the unfinished lines
come for a complete and an incomplete record alike. `--log <step>` prints the saved log of one step, from the runner's header
`== <step>: <log path>` of that run to the next one. The runner's `devbox-steps: trace`,
`result` and `untraced` lines are left out. `--json` prints the whole record as one
JSON object on one line: `run`, `at`, `client`, `branch`, `commit`, `target`, `scope`,
`complete`, `steps`, each with `name`, `key`, `outcome`, `seconds`, `code`, `mode` and
`failed_files` and `flaky_files`, and `unfinished_files`, each with `step` and `path`. The unfinished files are a
key of their own, because a stopped gate has no step line for the step that still ran. A landing script reads these and parses no text.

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
`.devbox/steps`, one entry per step and one per shard of a step with `shards=`. GitHub refuses a
matrix of more than 256 jobs, so the steps with no runner whose names share the part before the
first `:` are one entry, such as `typecheck:*`. A prefix with one step keeps the name of the step.
So does each step of a prefix that a runner step has too, or of which `DEVBOX_CI_APART`, step names
separated by spaces, holds one:

```
{"include":[{"step":"typecheck:*","shard":"1/1"},{"step":"lint","shard":"1/1"},{"step":"test","shard":"1/4"},{"step":"test","shard":"2/4"},...]}
```

A CI job runs `devbox verify --local --step <step> --shard <i>/<n>` per entry. `--shard` takes
one `--step` of a runner step and runs shard `<i>` of `<n>` of its test files. `--shard 1/1`, the one entry of a step with no runner and of a group, runs all of it. A shard carries
or selects inside its part as the whole step would. The shards are disjoint and together hold
every test file. The client splits them by the seconds the records
give each file, longest first, each to the shard with the least time so far, and by path when
no record timed a file. `--local` starts the declared services in docker, as on a laptop.

**The test files of a pytest shard come from pytest.** pytest runs every file it is given, and
reads no `testpaths`, `--ignore`, `--ignore-glob`, `norecursedirs` or `collect_ignore` for it.
So under `--local` the client asks the step's pytest which files it collects, and splits that
list. The setup of a local gate (when it runs) and the services start first. Then the step's
command runs with `--collect-only --verbosity=-1` and no file, in the step's folder, after
`DEVBOX_ENVIRONMENT`. The client keeps
the file of each test that pytest prints, relative to the checkout root. MEASURED before it: a
CI shard ran test files outside `testpaths` and test files that a conftest ignores,
and failed on modules that only another environment holds.

A pytest shard on a target collects in the workspace, because the client plans before the
workspace's pytest can run. The plan splits the files of pytest's name rule, `test_*.py` and
`*_test.py`, and gives the step runner a `collect` line. After the setup and the services, the
runner runs the same collection in the step's folder. The shard keeps the files of its part
that pytest collects. A collected file that the name rule missed goes to one shard by its place
in path order among those files, so each shard of one split runs every collected file once.
Such a shard also runs when its part of the name rule's list is empty.

- **No test collected.** pytest's exit 5 is an empty list, and the shard runs no file. On a
  target the step reads `carried`.
- **A collection that fails stops the run.** Another exit, or an output that names no test file
  or a file outside the step's folder, ends the run with exit 1 before any step. On a target the
  step fails with code 1 and runs no file. The message names the step, pytest's code and the
  last 20 lines of pytest's output. The unsharded step stops on the same collection error, and
  a split of the name rule's list would run the files that the project leaves out.
- **No collection.** A vitest shard keeps the name rule. `--plan` runs no pytest: it lists the
  files of pytest's name rule, and prints one line that says a run collects in the workspace of
  a target, or on this machine under `--local`.

CI keeps no record between runs unless the workflow caches `<git common dir>/devbox/`, and then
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
  `node_modules/` in a fraction of the time `npm ci` takes. A setup other than exactly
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
`devbox verify: stopped by SIGTERM`. It never claims a newer gate, and the next `devbox verify`
on the same synced files resumes it (see "Resumable gates"). `devbox cancel` cancels this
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
that clones (btrfs, xfs) shares the blocks, and any other gets a full copy. The rented
targets hold one workspace each and do not seed. MEASURED: an agent worktree gets a new, empty workspace on every
target, and its first run sent the whole git common dir and ran the whole setup.
`docs/specs/2026-11-15-prep-throughput-design.md` section 3 holds the design.

**No gate on a laptop by accident.** With no `.devbox.env`, `DEVBOX_LOCAL_GATE` decides. `ci`, the
default since 4.0, runs it here only when `CI` is set or `--local` is given. `always` runs the
gate here, as releases before 4.0 did by default. `never` refuses both. A refusal exits 2.

### Resumable gates

A gate that the watchdog stops at `DEVBOX_GATE_MAX_SECONDS` used to keep nothing: every step
and every test file that had passed ran again, so a suite that ran out of time ran out of time
again. MEASURED: a full gate was stopped at its limit again and again, each time after its
type check, lint and builds had passed. A gate now keeps a ledger of the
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
stopped it (exit 10), the memory cap killed it (exit 7), a SIGTERM that is not a cancel by a
newer gate stopped it (exit 143), or the client died before it returned. A gate that returned a
failure is a result, and the next run is a full one. A cancel by a newer gate (exit 14) leaves
its ledger to that newer gate. After a stop,
`devbox verify` fetches the ledger with the `ledger` verb and resumes at once, on any target and
any lane, up to `DEVBOX_MAX_RESUMES` times; each resume has its own `DEVBOX_GATE_MAX_SECONDS`. A
client that died leaves a marker in its private directory, and the next `devbox verify` of that
worktree resumes. A SIGTERM asks the client to end, so after exit 143 no resume starts in the
same run. The client sends the `cancel` verb for its own gate, fetches the ledger, writes the
record of the stop with the failed and the unfinished test files, and exits. The marker stays,
and the next `devbox verify` on the same synced files resumes. MEASURED: a landing that wrapped
the gate in its own time limit stopped it with SIGTERM, each record of those stops named no test
file, and the agent ran the whole gate again to read what had failed. A file that was running at two stops in a row is named as a possible hang.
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

## Renting: devbox rent

`devbox rent` is the only way to rent a target. A person or an agent runs it, and
`devbox verify` never rents on any path. `docs/rented-targets.md` holds the design of the three
rented targets, and section 2 of it the commands.

```
devbox rent up <provider> [--count N] [--into <checkout>]... [--hours H]
devbox rent status [<provider>]
devbox rent down [<target>... | runpod | --all]
```

`<provider>` is `hetzner`, `digitalocean` or `runpod`. The provider's token and settings come
from the project's `.devbox.env`, as the sections below list them.

| Command | Does |
|---|---|
| `up hetzner`, `up digitalocean` | Makes `--count` VMs for the project, 1 by default and 20 at most, in parallel, and waits until each takes a gate. Writes each ready VM as a target, such as `hz1` or `do1`, into the project's `.devbox.env`, with its address, its pin and its own password. A VM that fails its boot deletes itself; `up` keeps the ready ones |
| `--into <checkout>` | Writes the targets into the `.devbox.env` of another project's checkout too. Give it once per checkout. The other file receives no provider token, and the records stay in the project that rented. The other project's `.devbox/rented/<target>/link` names this project's state folder, so its gates find the record |
| `--hours H` | From 1 to 999. Each VM deletes itself `H` hours after `up` started, busy or not. Without it, a VM deletes itself only when idle |
| `up runpod` | Makes or reuses this checkout's pod, and replaces a pod that stopped or runs another release. Refuses `--count` above 1, `--into` and `--hours` with exit 2, and writes no `.devbox.env` line |
| `status` | One line per rental of the project: `TARGET PROVIDER STATE ADDRESS AGE`, from one list call per provider. A VM the provider reads gone leaves every `.devbox.env` that names it. A VM read under a token that did not rent it shows `token changed`, and keeps its lines. A link of another project shows `linked` with the checkout that rented it. A record of an older client shows as `legacy` with its folder. `status <provider>` lists one provider |
| `down <target>...` | Deletes each named VM, confirms the delete with a not-found read, and removes its lines from every file that names it at the record's address, and the links. A link of another project exits 2 and names the checkout whose `down` deletes it |
| `down runpod` | Deletes this checkout's pod |
| `down --all` | Deletes every rental of the project, and every rental an older client recorded in a worktree's git dir |

```
$ devbox rent up digitalocean --count 2
==> renting 2 DigitalOcean droplets for my-app: do1 do2
...
==> 2 of 2 ready
```

**Every checkout of the project shares a rented VM.** The state lives in `.devbox/rented/` of the
main checkout, which git and the sync both ignore, and the VM is a target of the project's
`.devbox.env`, which every linked worktree reads. A gate of any checkout then spreads its runs
over the deployed targets and the rented VMs by rules 1 to 3 of **Choosing a target**. The
rental outlives the worktree that made it. A pod is this checkout's alone, at rule 4.

**Names and marks.** A VM is named `devbox-<project>-<target>-<4 hex>` after `DEVBOX_PROJECT`.
A Hetzner server carries the labels `devbox=rented`, `devbox-project=<project>` and
`devbox-owner=<10 hex>`, and a droplet the tags `devbox:rented`, `devbox-project:<project>` and
`devbox-owner:<10 hex>`. `<10 hex>` is a hash of this laptop's machine id, so the console
shows the project and the owner, and no laptop name. A client deletes only a VM that carries
its own owner mark.

**A rental ends by itself.** A VM deletes itself after its idle time with no gate, 2 hours by
default, and at `--hours` when given. Its lines stay in `.devbox.env` until `devbox rent
status`, `devbox rent down` or a gate finds it gone and removes them. The host-key pin refuses
any other host at the old address meanwhile, so a stale line never sends its password. A gate
of an `--into` project follows its link to the record, and reads the VM with the token of the
project that rented it.

**Git must ignore each `.devbox.env` that `up` writes.** Each one receives a gate password, so
`up` asks `git check-ignore` in each checkout, its own and each `--into` one, before any VM is
made. A file git would commit exits 2, and the line names the file and the repair: add
`.devbox.env` to that checkout's `.gitignore`.

**The token print.** A record keeps `tokenPrint`, the first 16 hex of the sha256 of the token
that rented the VM. A token of another Hetzner project or DigitalOcean team answers 404 for a
VM that still runs, so a not-found answer counts as gone only under the token of that print. A
record with no print reads as any token's.

**One name, one VM.** A `.devbox.env` that already names the target at another address is
never written: `up` names that file as not wired, writes the other files, and exits 1. A
removal passes the record's address, so it never removes the lines of another VM of that name.

**Private files.** Every file under `.devbox/rented/` is mode 0600, in folders of mode 0700,
whatever the umask of the shell that runs `devbox rent` or a gate.

**One client major per VM.** A VM runs the server half of the client release that rented it.
Every checkout that reaches it pins that client major, or its handshake fails. The repair is
`devbox rent down <target>`, then `devbox rent up <provider>` from a client of the new major.

**Two runs at once.** The project's rental lock, `.devbox/rented/lock`, holds while `up` picks
target names and while any command writes a record or a `.devbox.env`. A run waits for it up to
900 s, then exits 4.

| Exit | `devbox rent` |
|---|---|
| 0 | done |
| 1 | a failure: no VM became ready, an API call failed, a line could not be written, a file names the target at another address, or a not-found answer came under another token |
| 2 | a refusal or a usage error: a name with no rental, a `.devbox.env` that git does not ignore, a link of another project named to `down` |
| 3 | every VM failed its boot, or the pod did not become ready |
| 4 | the rental lock or this checkout's pod was held by another run |
| 6 | a pod refused, because `DEVBOX_SERVICES` names `rabbitmq` |

`devbox rent` keeps these codes under `DEVBOX_STRICT=1`. When no VM became ready, `up` exits
with the code every VM failed with when they share one, else 1.

**The removed commands.** `devbox hetzner` and `devbox digitalocean` are gone, and so is the
per-worktree rental that `devbox verify` made: either word exits 2 and names `devbox rent`.
`devbox runpod up|status|down` stays as another name of `devbox rent up|status|down runpod`.
A record an older client kept in a worktree's git dir is never reused: `devbox rent status`
lists it as `legacy`, `devbox rent down --all` deletes its rental, and its VM deletes itself
when idle in any case.

## Rented RunPod target

RunPod is a rented target: `devbox rent up runpod` rents a CPU pod for this checkout, and the
pod deletes itself when it is idle. `docs/rented-targets.md` holds the design of the three
rented targets. The targets in `DEVBOX_TARGETS` come first. Put the RunPod key in the
developer's ignored `.devbox.env` (mode 0600):

```bash
RUNPOD_KEY='your-account-api-key'
DEVBOX_RUNPOD_IDLE_SECONDS=7200
```

A run uses this checkout's ready pod only when no listed target can take the gate (rule 4 of
**Choosing a target**). `devbox verify --target runpod` and
`devbox run --target runpod -- <command>` use it at once. A gate never makes or replaces a pod.
With no ready pod, or a pod that stopped, runs another release or deletes itself,
`--target runpod` exits 2 and names `devbox rent up runpod`. A gate that rule 4 chose goes on
without the pod instead, as for a checkout with no pod. Missing credentials and
invalid settings fail without running a local gate. The key is read only from this file, never
from a project's credential loader or an exported fallback. Worktrees use their own file when
present and otherwise inherit the main checkout's file. The client refuses the older
`DEVBOX_BACKEND` and `devbox verify --runpod` by name.

The client needs `bash`, `jq`, `curl`, `ssh`, `ssh-keygen`, `rsync`, `flock`, `gzip`,
`base64` and `timeout`. The account
key never enters command arguments, logs or the remote pod. RunPod injects a separate
pod-scoped key for self-management; the runtime saves it in a root-only header file and
removes it from the environment before starting SSH and test processes.

**The pod runs the release's workspace image.** The client creates the pod from the image
that its own `release.image` names, by digest, with no registry credential. That image holds
every feature in `server/workspace/features/`, in the order of
`server/workspace/release.features`, and rsync, curl, jq, procps and the `dev` user with sudo. The create request replaces
the image's start command: the pod installs `openssh-server`, which the image leaves out on
purpose, writes this rental's root key and starts the runtime and its idle watcher. A client
with no `DEVBOX_COMMIT` or `release.image` beside its `VERSION`, such as a client run from a
devbox checkout, refuses with exit 2 before any API call. Install a released client.

**`DEVBOX_RUNPOD_IMAGE` is deprecated.** The client ignores its value and prints one line that
names the key and devbox 5.0.0, which removes it. A config that sets it still rents. Delete the
line from `.devbox/config.env` or `.devbox.env`.

With `postgres` in `DEVBOX_SERVICES`, devbox gives the pod what a deployed target gives a
workspace: pgvector Postgres 16 on 127.0.0.1:5435, a role with CREATEDB and CREATEROLE that owns
its database, and the URL exported under `DATABASE_URL`, or the `postgres=` name of
`DEVBOX_SERVICE_ENV`. No feature of the release image carries pgvector Postgres 16, so the pod
installs it. A pod has no broker: a project whose `DEVBOX_SERVICES` names `rabbitmq` is refused
with exit 6 by `devbox rent up runpod`, before any pod is rented, and by a gate on a pod. Run
that gate on a deployed target or a rented VM. Optional `DEVBOX_PROVISION` installs more system packages and services as
root; optional `DEVBOX_ENVIRONMENT` configures them as `dev`. After the provision,
`devbox-requires-local` checks `DEVBOX_REQUIRES` on the pod as `dev`, and an unmet token exits 6
before setup, as on a deployed target. `DEVBOX_SETUP` and the steps then run as `dev`. A pod
cannot run its own Docker daemon, so it has no pool and no workspace containers: the pod
itself is the workspace.

**The container disk** is the release image's size on disk plus 20 GB. When `release.image`
names no size, the pod asks for the whole disk its vCPU count allows, 10 GB per vCPU. That
bound is not measured on a real pod yet. A `DEVBOX_RUNPOD_CPUS` whose bound is too small is
refused with exit 2, and the message names the vCPU count that fits.

The shared sync helper copies edits, deletions and linked-worktree Git metadata, preserving
the actual branch. It excludes real env files, private keys, rental state, the vendored
client clone in `vendor/devbox/`, the Claude Code logs, worktrees and session state under
`.claude/`, and local build output, and protects dependency caches. Every
other file under `vendor/`, such as a vendored wheel or npm tarball, is sent. The CPU budget is the smaller
of `DEVBOX_WANT_TOKENS` and vCPUs minus one, or vCPUs minus one when the config sets no
`DEVBOX_WANT_TOKENS`; a shape below the project's minimum is refused.

Successful and failed gates leave the rental available for reuse until its idle timeout.
`devbox rent up runpod` makes or reuses the pod without running a gate; `devbox rent down
runpod` deletes it now. `devbox rent status runpod` reconciles its record against the provider.
`devbox runpod up|status|down` is another name of these three commands. `devbox rent up
runpod` replaces a pod that has self-terminated, a pod that has stopped, and a pod that runs
the image of another release, such as one an older client made from `DEVBOX_RUNPOD_IMAGE`. A
gate replaces none of them. A new pod has 1200 seconds to answer over ssh, because it pulls the
release image before it starts; that time is not measured on RunPod yet. A pod that is gone
before its ssh answers deleted itself, and `devbox rent up runpod` exits 3. One run holds the
pod's lock; a second is refused with exit 4. Different checkouts use distinct rentals and SSH
keys. Global SSH config is untouched.

Pod names are `devbox-cpu-<hostname>-<machine-hash>-<random>`: eight characters of the
sanitized laptop hostname, ten hex characters of SHA-256 of its system machine ID, and a
fresh 32-character random hex suffix. Two developers with the same hostname get different
machine identifiers; separate rentals remain distinct even on cloned laptops. Cleanup also
accepts the older random-only names, and always checks the exact saved name against the API.

Configuration defaults are `DEVBOX_RUNPOD_CPUS=16`, `DEVBOX_RUNPOD_IDLE_SECONDS=7200` (at most
28800), and `DEVBOX_RUNPOD_MAX_HOURLY=1` in USD. Optional `DEVBOX_RUNPOD_REGIONS` is a
comma-separated data-center list. The price check occurs after allocation; an unacceptable
price triggers deletion but the first seconds can bill. These settings apply to new rentals;
run `devbox rent down runpod`, then `devbox rent up runpod`, to replace a pod with changed
settings. The former
`DEVBOX_RUNPOD_SECONDS` lifetime setting is rejected so it cannot silently change meaning.

The start command writes `server/bin/devbox-runpod-runtime` and
`server/bin/devbox-rented-idle` into the pod and runs the runtime. It supervises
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
read that finds no pod, or the pod with the status `TERMINATED`. A later `devbox rent status` or gate reconciles a pod that terminated itself.
An interrupted create is recovered by its unique owner name; ambiguous matches are refused.

Rental state and keys live in `.devbox/rented/runpod-<slug>/` of the project's main checkout,
one folder per checkout. Output, rental metadata,
the source diff and exit code are saved under `.build/devbox/runpod/`. The gate on a pod sees
`DEVBOX_TARGET=runpod`. Commands may write
reports into `$DEVBOX_RESULTS`; those are downloaded even after command failure. No local
test fallback is taken. A failed report download or unconfirmed deletion fails an otherwise
successful run without hiding an existing command failure.

RunPod's [v2 API](https://docs.runpod.io/api-reference/overview), `https://api.runpod.io/v2`,
supplies CPU allocation. It places one CPU flavor per create, so the client tries `cpu5g`,
`cpu3g`, `cpu5c`, `cpu3c`, `cpu5m` and `cpu3m` in that order, and the next one after HTTP 400
or 403. It has no name filter, so the client reads every page of the pod list and matches the
name itself. RunPod's create reference does not say whether it takes an image reference by
digest. A real pod took one on 2026-12-14 and was ready 117 s after the create.
[public SSH](https://docs.runpod.io/pods/configuration/use-ssh) supplies file transfer and execution.
The [injected environment](https://docs.runpod.io/pods/templates/environment-variables)
supplies the pod ID and scoped API key. The v2 API accepts that key for the pod's own read and
delete, and refuses it for the account's pod list. RunPod removed REST v1, and with it
`rest.runpod.io`, and deprecated the GraphQL API the runtime used before.

## Rented Hetzner target

A Hetzner Cloud server is the second rented target, and a rented VM. The client creates it
from Hetzner's plain `debian-13` image, and the server installs the server half of the
client's own release at its first boot. It then runs the same gate account, pool and watchdog
as a deployed target, with the release's workspace image. The client reaches it as
`devbox-gate`, through the gate transport, and the gate runs there exactly as on a deployed
target. Only the lifecycle differs: `devbox rent up hetzner` creates the server, and the server
deletes itself when it is idle, or at `--hours` when given.

```bash
HCLOUD_TOKEN='an API token of the Hetzner project for devbox'
DEVBOX_HETZNER_SERVER_TYPE=cx43,ccx33,ccx43
DEVBOX_HETZNER_LOCATION=nbg1
DEVBOX_HETZNER_IDLE_SECONDS=7200
```

**Use a Hetzner project for devbox alone.** Hetzner has no token scoped to one server, so
each rented server holds a project token to delete itself. Code that a gate runs can read
everything a workspace can reach, and a project token can delete every server of its
project. In a project that holds only devbox servers, the worst that token can do is delete
devbox. Give the token Read & Write access, because the client creates and
deletes servers with it.

`devbox rent up hetzner` makes the servers and writes each as a target `hz<n>` into the
project's `.devbox.env` (**Renting: devbox rent**). A gate then joins them by rules 1 to 3 of
**Choosing a target**, beside the deployed targets. `devbox verify --target hz1` and
`devbox run --target hz1 -- <command>` use one server at once. A gate never creates a server.

```bash
devbox rent up hetzner --count 2   create two servers, wait until each takes a gate, list them
devbox rent status hetzner         compare the saved records with the API
devbox rent down hz1               delete the server now, confirm it is gone, remove its lines
```

What `devbox rent up hetzner` does for each server, in order:

1. It reads its own release from its tree: `VERSION`, `DEVBOX_COMMIT` and `release.image`,
   which `tools/export-client.sh` writes into every released client. A client without them,
   such as one run from a devbox checkout, is refused with exit 2 before any API call: install
   a released client.
2. It reads the disk of each type of `DEVBOX_HETZNER_SERVER_TYPE` (`GET /server_types`), and
   skips a type whose disk is smaller than the release image's size on disk plus 40 GB. When
   `release.image` names no size, the 40 GB margin alone is checked. These reads also prove
   the token before any create. No type that fits exits 2.
3. It makes an ed25519 host key and a gate password of 32 or more characters for this server
   alone. The deployed targets' `DEVBOX_GATE_PASSWORD` never goes to Hetzner.
4. It creates the server with cloud-init user data that holds the host key, the token, the
   password, the server's name, the idle time, the `max-until` epoch of `--hours` when given,
   the line `<tag> <sha> <image@digest>` of its release, `server/bin/devbox-vm-runtime` and `server/bin/devbox-rented-idle`. The user data
   is JSON, which cloud-init reads as YAML, and the client refuses user data over the 32 KiB
   Hetzner accepts. The types are tried in order. A type that Hetzner refuses with HTTP 412
   `resource_unavailable`, no capacity in the location, passes to the next type, with one
   line that says so. Any other refusal stops the run. When every type is refused, the run
   fails and names each type and its reason.
5. It waits, at most `DEVBOX_HETZNER_READY_SECONDS` (660 by default), until the server takes
   its password and its watchdog reports `ok`. ssh accepts only the host key the client made,
   from the first contact on. Hetzner gives a new server an address that another server held,
   and a key recorded on the first contact would refuse the next rental at that address. The
   660 seconds are twice the measured install at boot: a `ccx33` was ready in 304 s.
6. It writes the server as a target into the project's `.devbox.env` and each `--into` file,
   then removes the password file from the rental's folder. A gate probes the server like a
   deployed target, and affinity records it like any listed target.

On the server, `server/bin/devbox-vm-runtime boot` runs once:

1. It reads the server id from the metadata service and writes the API header file.
2. It starts the idle watcher, `devbox-rented-idle.service`, and enables the block unit.
3. It blocks the workspace containers from the metadata service.
4. It records the release line in `/etc/devbox/rented/release`.
5. It removes the copies of the user data that cloud-init keeps.
6. It clones the release tag from `https://github.com/launchwrighthq/devbox.git` into
   `/opt/devbox`, and refuses a HEAD that is not the release's sha.
7. It runs `infra/bootstrap.sh --firewall=1`.
8. It installs docker.
9. It pulls the release image by its digest, with no login.
10. It runs `server/install.sh --local` with the release image and the features of
    `release.features`, and the pins of `release.args` in its environment.
11. It runs `devbox-image-check --local` on the image.
12. It sets the gate password, LAST.

Steps 4 to 12 hold the shared activity lock, so the idle watcher cannot delete the server
while it installs. **A failed step deletes the server at once.** `devbox rent up` then reads
the server gone before it became ready, names it, and keeps the other servers; with no server
ready, it exits 3. The message names the release, and
`./deploy <target>` of the same tag on a VM the operator keeps shows the failure with its
output.

The client reads an accepted password as "ready", so no gate reaches a workspace before the
block and the install are in place. The block is one rule,
`iptables -I DOCKER-USER -d 169.254.169.254/32 -j DROP`, and each watch pass puts it back if
a firewall reload removed it. A reboot removes it too, and dockerd restarts the workspaces
while it starts. So `devbox-rented-block.service` inserts the rule on every boot before
`docker.service`, and `docker.service` does not start without it. The token stays in
`/etc/devbox/rented/token`, mode 0600, which only the runtime reads.

The idle rule is RunPod's, in `server/bin/devbox-rented-idle`. gate-root holds a shared lock
on the activity file for each gate verb, and the run's `lock` verb holds it from the start of
the run to its end. The watcher deletes the server only when it can take that lock
exclusively and no verb has run for `DEVBOX_HETZNER_IDLE_SECONDS`, after the API confirms the
server's name and its `devbox=rented` label. A verb that arrives during the deletion exits 75.
With `--hours`, the watcher also deletes the server at its `max-until` epoch, while a gate
runs or not.

`devbox rent down` and the cleanup of a server that never became ready check the `devbox` and
`devbox-owner` labels, send the delete, and then require a not-found read before the record
says "deleted". A server that the API does not confirm as gone fails the command, and a later
`down` tries again. The record lives in `.devbox/rented/hz<n>/` of the project's main
checkout, which git and the sync never see. HCLOUD_TOKEN reaches curl as a header file, never
as an argument.

The defaults are the types `cx43,ccx33,ccx43` in `nbg1` and 7200 seconds idle (at most 28800).
On 2026-12-14 `cx43` had no capacity in `nbg1`, and a `ccx33` ran a real gate. The list runs from the cheapest type to `ccx43`, 16
dedicated vCPU and 64 GB. The install sets no `DEVBOX_TOTAL_TOKENS`, so the pool of each
server counts its own cores. Settings apply to new servers: run `devbox rent down hz1`, then
`devbox rent up hetzner`, to replace a server with changed settings. A server runs the server
half of the client release that created it. When the handshake refuses that server, the repair
is the same two commands from a client of the major every checkout pins.

The exit codes of `devbox rent` are under **Renting: devbox rent**. A gate on a rented server
has the exit codes of a gate on a deployed target.

## Rented DigitalOcean target

A DigitalOcean droplet is the third rented target, and a rented VM like the Hetzner server.
Everything under **Rented Hetzner target** holds for it, with the provider's own names below.
`devbox rent up digitalocean` creates the droplet from DigitalOcean's plain `debian-13-x64`
image, the droplet installs the server half of the client's release, and the gate reaches it as
`devbox-gate`, as the target `do<n>` of `.devbox.env`.

```bash
DIGITALOCEAN_TOKEN='a custom-scoped token of the DigitalOcean team for devbox'
DEVBOX_DIGITALOCEAN_SIZE=c-8,c-16
DEVBOX_DIGITALOCEAN_REGION=lon1
DEVBOX_DIGITALOCEAN_IDLE_SECONDS=7200
```

```bash
devbox rent up digitalocean --count 3   create three droplets, wait until each takes a gate, list them
devbox rent status digitalocean         compare the saved records with the API
devbox rent down do1                    delete the droplet now, confirm it is gone, remove its lines
```

**Use a DigitalOcean team for devbox alone.** A token cannot be scoped to one droplet, so the
droplet's own token can delete every droplet of its team. Make a custom-scoped token with
`droplet:create`, `droplet:read` and `droplet:delete`. The real rentals so far ran on a
full-access token, so no other scope the create needs is recorded yet.

| Key | Default | Holds |
|---|---|---|
| `DIGITALOCEAN_TOKEN` | none, required | the API token. Only `.devbox.env` sets it, and it reaches curl as a header file |
| `DEVBOX_DIGITALOCEAN_SIZE` | `c-8,c-16` | the size slugs, tried in order. `c-8` is 8 vCPU and 16 GiB at $0.25 per hour, `c-16` 16 vCPU and 32 GiB at $0.50 per hour. A `c-8` ran a real gate on 2026-12-14 |
| `DEVBOX_DIGITALOCEAN_REGION` | `lon1` | the region slug; the CPU-optimized sizes exist in a few regions only, and `fra1` offers neither default |
| `DEVBOX_DIGITALOCEAN_IDLE_SECONDS` | 7200 | the idle time, at most 28800 |
| `DEVBOX_DIGITALOCEAN_READY_SECONDS` | 1260 | the ready time, in the environment: twice the 630 s a `c-8` took to become ready |

- **Tags replace labels.** The droplet carries `devbox:rented`, `devbox-project:<project>` and
  `devbox-owner:<10 hex>`. The client checks the `devbox:rented` tag and its own owner tag
  before a delete, and the droplet's own watcher checks its id, its name and the
  `devbox:rented` tag.
- **No capacity** is a create refused with HTTP 422 `unprocessable_entity` whose message names
  the size or the region as unavailable. That size passes to the next one. Every other refusal
  stops the run. A size the region does not offer gave that answer on a real create.
- **The user data** may hold 64 KiB.
- **A powered-off droplet is still billed.** Only a confirmed delete stops the bill, so the
  watcher and `devbox rent down` delete the droplet and never power it off.
- **The user data works as written.** cloud-init on `debian-13-x64` takes the host key in the
  user data and the cloud-config written as JSON: a real droplet answered with the pinned key
  from the first contact and ran the runtime.

The record lives in `.devbox/rented/do<n>/` of the project's main checkout. The exit codes of
`devbox rent` are under **Renting: devbox rent**.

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
| `runners` | `{}` | a JSON object of step name to runner label, such as `{"test": "ubuntu-latest-8-cores"}`; a step it does not name runs on `runs-on`. It may name a group, `typecheck:*`; a step of a group that it names gets a job of its own, and so does each other step of that group |
| `skip-steps` | none | step names, separated by spaces, that the matrix leaves out, or a name that ends in `*` for each step that starts with the rest. The other steps of a group that loses one get a job each. A name that no step holds fails the run |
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
| `devbox verify --target <name>` | The same, on one target: a name from `DEVBOX_TARGETS`, a rented VM among them, or `runpod` for this checkout's ready pod. | You want one target, to compare two or to warm a workspace. |
| `devbox verify --full`, `--changed`, `--fresh` | Sets `DEVBOX_RERUN` for this run: `--full` carries, narrows and selects nothing and traces every step again, `--changed` does whatever the config says. `--fresh` is `--full`, and discards the ledger of a stopped gate instead of resuming it. | A landing that wants every test file from one run, or a check after a host redeploy. |
| `devbox verify --step <name>` | Runs only the named steps; repeat it for more. A name that ends in `*`, such as `--step 'typecheck:*'`, is every step that starts with the rest. The record is partial and never makes the gate green. | A CI shard. |
| `devbox verify --file <path>` | Runs exactly that test file, in the step that owns it, whatever carries; repeat it for more. The path is relative to the checkout root. A path that no runner step owns exits 2. `--step` beside it adds steps. The record is partial, and no carry reads it as a pass of the step. | You wrote or changed one test. |
| `devbox verify --failed` | Runs the failed and the unfinished test files of the newest record of this branch, and its failed steps with no runner. A runner step that failed and named no file runs as a whole. With nothing to run it says so and exits 0. | After a red gate, when you fixed the cause. |
| `devbox verify --step <name> --shard <i>/<n>` | Runs shard `<i>` of `<n>` of one runner step's test files, split by the seconds the records give each file. A pytest step's test files are the files its pytest collects: with `--local` the client asks it before the plan, and on a target the step runner asks it in the workspace. The record is partial. | A CI job of `devbox ci matrix`. |
| `devbox verify --plan` | Prints what each step would do, `carry`, `narrow <n> files`, `select <n> files` or `run`, and why, with one line per test file and its reason under a step that narrows or selects. Nothing runs and no host is asked. With `--json` it prints a JSON list with one object per step: `step`, `action` (`carry`, `narrow`, `select` or `run`), `plan`, `reason` and `firstDiff` as the `plan` line of the record has them, and `files`, each with its `path`, `reason` and `firstDiff`. | Before a run, to see why a step runs or carries. |
| `devbox result [--failed-steps \| --failed-files [<step>] \| --log <step> \| --json]` | Prints this checkout's newest record, one line per step with its outcome, seconds and code, then the verdict; or its failed steps or failed test files, one per line, the unfinished test files after the failed ones with the suffix ` (unfinished)`; or the saved log of one step; or the whole record as one JSON object. Exit 1 when there is no record. | A landing script that needs the failed steps and files, or the log of a step that failed. |
| `devbox probe [--local] <rev>` | Runs each failed test file of the newest record at `<rev>`, in a temporary worktree, through `devbox run` or here with `--local`, and prints `probe <step> <path> pass\|fail` per file. | A landing script that must tell a failure the branch made from one `<rev>` already had. |
| `devbox probe --record [--local] [--from <worktree>] [--wait <s>] <files...>` | Runs the named failed test files in the current checkout, with no worktree, through `devbox run` or here with `--local`. Prints `probe <step> <path> pass\|fail` per file, then the `verify: failures {json}` line when a file fails. `--from` names the checkout whose newest record and steps file give each file its step. `--wait` waits that many seconds for the lock of another probe. | A landing script that runs the failed files of a gate again in a detached worktree of the merged base. |
| `devbox why <step> [<test file>]` | Prints the nearest stored pass of the step, or of one of its test files: its branch, run and target, and the paths whose content differs here (**The pass store**). Runs nothing. | A test ran, or carried, and you want to know why. |
| `devbox waste [--days <n>] [--step <name>] [--json]` | Prints the step-seconds of the gates of the last `<n>` days, 7 without the option, by plan and reason, by plan and by step, and the steps that ran twice on one content. | To find what your gates spend their time on. |
| `devbox flaky [--days <n> \| --run <run-id>] [--json]` | Prints the test files that passed only on a retry, with their counts. | A gate was green and named a flaky file. |
| `devbox reach [--branch <name>] <path>...` | Prints how many test files of each step read each path (**The reach of a path**). | Before you edit a shared file, or when one edit runs many tests. |
| `devbox reach --hubs [--step <name>] [--branch <name>]` | Prints the paths that most test files of a step read, and what each test file reads. `--save` writes them to `.devbox/reach.json`, and `--check` compares with it. | To find the import that makes every test run. |
| `devbox ci matrix` | Prints the GitHub Actions matrix of `.devbox/steps`: one entry per step, one per shard of a step with `shards=`, and one for the steps with no runner of one prefix. | The CI workflow's first job. |
| `devbox ci cache` | Prints the CI cache key and paths of the setup as one JSON object (**The setup of a local gate**). | The CI workflow's first job, for its setup job and its step jobs. |
| `devbox setup` | Runs `DEVBOX_SETUP` on this machine, with the setup skip and the key of `devbox verify --local`, and no step. Exits with the setup's status. | The CI workflow's setup job, before it saves the cache. |
| `devbox cancel` | Cancels this checkout's running gate, on this machine and on its target. The cancelled gate exits 14. Exit 1 when no gate of this checkout runs. | A gate you started by mistake. |
| `devbox run [--target <name>] -- <command> [args]` | Same joins, lane, token grant, sync and setup as `verify`, then runs `<command>` in the workspace instead of the steps, after `DEVBOX_ENVIRONMENT`, and returns its exit code. It asks the pool for `DEVBOX_MIN_TOKENS`, and it never runs on this machine: with no target configured it exits 2. | Re-running one test file or one scenario while you debug. Never a gate. |
| `devbox verify --local [--setup \| --no-setup]` | Runs the same steps on this machine, with the same runner and the same record, and never touches the network. It runs `DEVBOX_SETUP` first under `CI` or with `--setup`, and never with `--no-setup` (**The setup of a local gate**). | The host is down, you are offline, or you want to bisect a difference. Each CI step job. |
| `devbox compare [--target <name>]` | Runs both gates and diffs the outcome, not the clock. The remote gate runs as `verify` runs it, on the first target that grants, or on `--target`. | After you change the profile, the filter, or the workspace image. |
| `devbox rent up <provider> [--count N] [--into <checkout>]... [--hours H]` | Rents `N` Hetzner servers or DigitalOcean droplets for the project in parallel, waits until each takes a gate, and writes each as a target into the project's `.devbox.env` and each `--into` file. With `runpod`, makes or reuses this checkout's pod. Runs no gate. `devbox verify` never rents. | Before a batch of gates that need more machines than the deployed targets give. |
| `devbox rent status [<provider>]` | Lists the project's rentals and their state from the provider's API, removes the lines of a VM the provider reads gone, and lists a record of an older client as `legacy`. | To see what bills, or after a VM deleted itself. |
| `devbox rent down [<target>... \| runpod \| --all]` | Deletes the named rentals, confirms each delete with a not-found read, and removes each VM's lines from every file that lists it. | When the batch is done, or to replace a rental whose settings or client major changed. |
| `devbox runpod up\|status\|down` | Another name of `devbox rent up\|status\|down runpod`. | As `devbox rent`. |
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
listed target, a rented VM's name included, and `--target runpod`, `--target hetzner` or
`--target digitalocean` reads one provider block.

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
  waited on one host's lock for a long time showed as syncing. No host reports a lane wait,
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
  output in your terminal. `devbox rent up|status|down` and `devbox runpod up|status|down` run
  no gate and keep no file.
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

A provider has a block when `.devbox.env` sets its key (`RUNPOD_KEY`, `HCLOUD_TOKEN`,
`DIGITALOCEAN_TOKEN`), or when the project's rental state folder, `.devbox/rented/`, holds a
rental of it. A rental costs money, so a provider the file or a record knows is never left out
of the view.

```
runpod    runpod-laptop-app-main-a1b2c3  pod a1b2c3  16 vCPU  $0.50/h  up 1h12m  about $0.60 so far
                                         idle 4m, deletes itself in 1h56m
          runpod-laptop-app-fix-d4e5f6   record says pod d4e5f6, RunPod has no such pod: devbox rent status clears the record
          not recorded                   pod x9y8z7  devbox-cpu-...  16 vCPU  $0.50/h  up 3d2h  about $37.00 so far
          2 pods  $1.00/h  about $37.60 so far

hetzner   hz1            server 701  ccx43  EUR 0.0988/h  up 10m00s  about EUR 0.02 so far
          1 server  EUR 0.0988/h  about EUR 0.02 so far

digitalocean  do1           droplet 3004  c-16  $0.50/h  up 2h00m  about $1.00 so far
              1 droplet  $0.50/h  about $1.00 so far
```

- The RunPod block joins two sources on the pod name: the pod records of the project's state
  folder (`.devbox/rented/runpod-<slug>/pod.json`, one per checkout), and one `GET /pods` with
  `RUNPOD_KEY`, filtered to the names devbox gives its pods. A pod devbox did not create never
  shows.
- A row named by its folder is a pod the record and RunPod agree on. `not recorded` is a devbox
  pod no record of this project knows: another laptop, another project, or a lost record.
  `record says pod <id>, RunPod has no such pod` is a record whose pod is gone. Status never
  deletes anything and never changes a record: `devbox rent status` clears it.
- `about $0.60 so far` is the hourly price times the time up. It is an estimate, and the
  word `about` stays: the provider's invoice is the record of what was billed. The last row
  sums the live rentals.
- The idle line comes from the pod itself, over the record's own ssh config, within 10
  seconds. A pod whose idle clock moved in the last minute says
  `busy, or idle under 1m`: the pod's watcher moves that clock every 30 seconds while a gate
  runs, so a minute is the shortest idle time the view can tell from work. A pod that does
  not answer says `idle state unknown (no answer in 10s)`. A pod of another laptop has no
  key here, so it has no idle line.
- A rented VM, a Hetzner server or a DigitalOcean droplet, runs the full server half. A VM that
  `devbox rent up` listed in `DEVBOX_TARGETS` has a target line like a deployed target, and its
  gates are in the table. A VM that deleted itself reads as an unreachable target there, and
  its provider block says it is gone, with `devbox rent status removes its lines and its
  record`. The rows of the Hetzner block come from one `GET /servers` filtered to the
  `devbox=rented` label, and those of the DigitalOcean block from one `GET /droplets` filtered
  to the `devbox:rented` tag, each joined with the records of `.devbox/rented/<target>/` and
  named by the target. `devbox rent up` records the type's hourly price
  from the create answer, as `hourly` with its `currency`. The Hetzner block
  prices in EUR, and the RunPod and DigitalOcean blocks in USD. A record without a price (one
  made before the client recorded it, or a VM no record knows) says `price not recorded`,
  never a price looked up later at a rate that may have changed.
- In watch mode the provider APIs and the pods are asked at most every 30 seconds, whatever
  the interval: a price does not change during a rental, and every provider API has a rate
  limit. The gate of a rented VM is asked at every refresh, like any target.

`status` is a gate verb of protocol 7. A host on an older protocol answers it with nothing,
and the view says `deploy is due` for it. Deploy every target first (`./deploy --all --yes`
in the deployment directory), and only then move a consumer's pin to a release that raises
the protocol: a client also refuses to run a gate on a host on an older protocol.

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
| 6 | The workspace image of every deployed target, or the RunPod pod, does not satisfy this project's `DEVBOX_REQUIRES`. Also a gate on RunPod whose `DEVBOX_SERVICES` names `rabbitmq`: a pod has no broker, and the run is refused before anything runs on the pod. |
| 7 | The workspace's memory limit killed the gate. The gate was stopped, not failed. |
| 8 | No target can take this gate, also after the wait for an unhealthy target to clear, or the ceiling ran out with no grant. The gate did not run, here or there. One line per target says why. |
| 9 | A file a `.gitattributes` routes through Git LFS is a pointer, not its content, so the sync would ship the pointer. Nothing reached the host. Run `git lfs pull`. |
| 10 | The watchdog on the target stopped this gate: it ran past `DEVBOX_GATE_MAX_SECONDS`, or its workspace used under 5% of one core for `DEVBOX_GATE_STALL_SECONDS`. The message names the reason. This is not a test result. Do not rerun the gate unchanged. `devbox-pool` exits 79 with the reason on stderr, and the client maps that pair to 10. |
| 11 | The pool on the target lost this gate's queue ticket and could not write it again, so the gate did not run. This is not a test result. The pool's state directory on the host is gone or not writable: run `devbox doctor`. `devbox-pool` exits 78 with a `lost its queue ticket` line on stderr, and the client maps that pair to 11. A ticket the pool CAN write again comes back with its place in line, and the gate waits on (`docs/pool.md` section 3.5). |
| 12 | The pool on the granted target released the grant because the gate did not start within `DEVBOX_HOLD_PREP_SECONDS`, on two tries. The sync and the setup run under the grant, and took longer. The first release does not exit: the run queues once more, and the sync and the setup it finished make that target warm for the second try. The gate did not run. This is not a test result. The lane is warm after the second try too. `devbox-pool` exits 80 with a `released the grant: no go within` line on stderr, and the client maps that pair to 12. |
| 13 | Only with `DEVBOX_STRICT_TREE=1`: every step passed, and the synced files changed while the gate ran. The last line begins with `devbox: incomplete (` (**An edit during a gate**). The files on disk are not the ones that passed. Run the gate again on the files as they are now. |
| 14 | A newer `devbox verify` of this checkout, or `devbox cancel`, cancelled this gate. This is not a test result. When the `cancel` verb stopped the gate on its target, `devbox-pool` exits 79 with `devbox-pool: the cancel verb stopped this gate: <reason>` on stderr, or, from a host that predates that line, `devbox-pool: the watchdog stopped this gate: cancelled by a newer gate of this checkout`, and the client maps either pair to 14. |
| 75 | The pool on the host gave up waiting for tokens and ran nothing. Passed through from `devbox-pool`. |

3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 and 75 are devbox's own: 75 from the pool on the host, the
rest from this client. A steps file that breaks a rule of `dir=`, `shards=`, `requires=`, `memory=`, `workers=` or `cgroup=`, a
`--shard` that is not `<i>/<n>` with one `--step` of a runner step (or `1/1` of a step or a group with no runner), a `--file` that no runner step owns, `--failed` on a detached HEAD, a refused `DEVBOX_SERVICES`,
`DEVBOX_SERVICE_ENV`, `DEVBOX_WORKER_MEMORY` or `DEVBOX_STEP_MEMORY`, a `--setup` or `--no-setup` without `--local`, and a `--local` gate that declares services on a
machine with no docker each exit 2 before any target is asked. Every other non-zero code belongs to the project's gate. A gate that exits 79
of its own prints no watchdog line, so its 79 passes through as the gate's code, and a gate's
own 78 with no ticket line and its own 80 with no prep line do the same.

A SIGTERM from anything but a newer gate of the same checkout stops `devbox verify` with 143,
as a shell gives, and the line `devbox verify: stopped by SIGTERM`. The gate keeps its ledger,
and the next `devbox verify` on the same synced files resumes it. A SIGINT on a gate that runs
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
when the ceiling runs out, counted from the first join, with no grant on any target. Raise `DEVBOX_MAX_QUEUE_WAIT` in `.devbox.env`, run `devbox rent up <provider>` to add
rented targets, or set `DEVBOX_QUEUE_FULL_ACTION=local` to run the gate here instead, when this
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
| 1 | A provider API call failed: the RunPod, Hetzner or DigitalOcean API refused the key or gave no answer. |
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

### `devbox result`, `devbox why`, `devbox waste`, `devbox flaky`, `devbox reach`, `devbox probe`, `devbox ci` and `devbox setup`

These read the records, the steps file or the config and run no gate of their own, so strict
mode does not apply to them.

| Command | 0 | 1 | 2 |
|---|---|---|---|
| `devbox result` | printed | no record, or no saved log of that step | a usage error, or a directory outside a git checkout |
| `devbox why` | a stored pass was found, whether it matches or not | no stored pass, or `CI` is set | a usage error, an unknown step, a test file of a step with no `runner=`, or a directory outside a git checkout |
| `devbox waste` | printed | no record in the period: `no gate record since <date> under <dir>` | a usage error, or a directory outside a git checkout |
| `devbox flaky` | printed, also with no flaky file | no record in the period, or no record of that run | a usage error, or a directory outside a git checkout |
| `devbox reach` | printed, saved, or the check is green | no map, or the check is red | a usage error, a step with no `runner=`, a `.devbox/reach.json` that is missing for `--check` or cannot be read, or a directory outside a git checkout |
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
   `.devbox.env` that sets no `DEVBOX_TARGETS`, and rule 5 of the target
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
   `RUNPOD_KEY`, `HCLOUD_TOKEN` and `DIGITALOCEAN_TOKEN` come only from the file, in both
   modes.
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

A gate never rents. A gate on a rented VM has the codes of a gate on a deployed target. A gate on
this checkout's pod uses 1 to 4 for its own failures before the gate:

| Code | Strict | Meaning |
|---|---|---|
| 1 | 65 | An API call failed. |
| 2 | 66 | A setting, the token or the client's tree is wrong, or this checkout has no ready pod: none was made, or it stopped, runs another release or deletes itself. The message names `devbox rent up runpod`. Nothing was rented. |
| 3 | 67 | The pod did not answer as this rental within its ready time. |
| 4 | 68 | Another run of this checkout holds the pod's run lock. |

Strict mode maps them as it maps every other code. A RunPod gate whose `DEVBOX_SERVICES`
names `rabbitmq` exits 6 (70 strict) before anything runs on the pod.

`devbox rent` has codes of its own, under **Renting: devbox rent**, and strict mode does not
map them. Its 3 is a rental that did not become ready within its ready time (by default 660 s on
Hetzner, 1260 s on DigitalOcean and 1200 s on RunPod), or that was deleted before it became
ready. A rented VM deletes itself when a step of its install fails, and the message names the
release to install on a VM with `./deploy <target>` to see the failure. A pod deletes itself
when its start command cannot install sshd.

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
person acts. MEASURED: a leaked fixture transaction did exactly this again and
again.

`ssh root@<host> devbox-pool status` is the read for the other symptom, "the devbox is slow" rather
than one gate that hangs. A grant listed as `STALE held past DEVBOX_MAX_GRANT_SECONDS` is a gate
that took tokens and never gave them back. A gate whose project set a longer
`DEVBOX_GATE_MAX_SECONDS` is judged by that limit, counted from its `go`, as reconcile judges
it, and its line reads `STALE held past its own DEVBOX_GATE_MAX_SECONDS of <N>s` once it passes
it. Read the load line under the first line before you
chase a gate at all: a full pool beside a load average far below the core count is a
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
on the host and cannot reach `docker`. The way out is a rotation (**Deploy from the laptop** in `docs/operating.md`,
and `infra/README.md`), after which every old copy gets exit 3.

**The pin is only as good as the line a developer pastes.** The client trusts no first
contact: it sends the gate password only to a host whose ed25519 key has the fingerprint in
`DEVBOX_TARGET_<NAME>_HOSTKEY`. That line comes from `./deploy`, which reads it over the
operator's root ssh. A pin that reaches a developer through a channel an attacker controls
defeats it, so the operator hands it over with the gate password. A rented Hetzner server or
DigitalOcean droplet needs no line from the operator: `devbox rent up` makes its host key and
writes the fingerprint of that key as its pin.

**The stall rule can stop a gate that waits on the network for 20 minutes.** The watchdog
stops a gate whose workspace used under 5% of one core for `DEVBOX_GATE_STALL_SECONDS`. No
gate in the recorded history waits that long, and the value is a per-host key in
`/etc/devbox/config`, so it moves without a release.
