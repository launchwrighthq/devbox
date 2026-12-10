# Throughput: warm new workspaces, and admit on host pressure instead of tokens

Date: 2026-11-15
Status: in-progress. Parts A and B are merged on local main with the full gate green, and P1 and P3 are measured (section 8); P2, the release and the deploy are open.
Subject: a new workspace starts from a copy of a warm workspace of the same owner and project,
and a host admits the next queued run while it has idle cores and its memory and disk pressure are low, rather
than while a count of tokens that projects guessed is free

This spec continues `docs/specs/2026-11-13-late-binding-queue-design.md`. That spec kept the
token pool as the one admission rule, put the preparation under the grant (its D2), and
assumed that a warm lane prepares in seconds. Section 1 measures two things it did not plan
for: most runs now prepare on a cold workspace, and the token count a project asks for has
little to do with the cores its run uses.

## 1. Why

### 1.1 Tokens against use

MEASURED 2026-11-15, over a few minutes, on the hosts of one deployment, every one with
`DEVBOX_CPU_LIMIT=0`:

- The share of tokens granted ran far above the share of cores in use.
- Hosts held every token, with a run queued, while most of their cores stood idle.
- Most of the large grants were still preparing (`npm ci`, the rsync of the checkout or of the
  git common dir), and used a small fraction of their tokens in cores between them.
- One small grant used several times its token count in cores (vitest).

A token is a number each project guesses once in `DEVBOX_WANT_TOKENS`. With the CPU limit off
it caps nothing, and the figures above show it wrong in both directions: a large grant that uses
a fraction of a core keeps a host "full", and a small grant that uses most of a host is
invisible to the pool. `README.md` already records the same gap ("Reservations ran several
times actual usage"). Asking every project to measure and correct its count is work per project
that goes stale with every change to its suite.

### 1.2 The host already reports the truth

Linux reports pressure stall information (PSI): the share of wall time in which runnable work
waited for CPU, memory or I/O, in `/proc/pressure/{cpu,memory,io}`. MEASURED 2026-11-15, at one
moment, on hosts of the same deployment: a host with a load average above its core count showed
real CPU contention in its pressure; a host whose load average read calm showed a small memory
pressure, with swap in use, that no other figure named. The load average cannot tell CPU
contention from processes in uninterruptible sleep. Pressure names which resource is short.
Every host of the deployment exposes it (cgroup v2).

### 1.3 Cold workspaces

MEASURED 2026-11-15: on every host, about half of the workspaces belonged to one-shot agent
worktrees. One such workspace's home volume held a few GiB, about half of it the git common dir
and most of the rest `node_modules/`, with the npm cache beside them.

Each worktree has its own slug, so an agent worktree gets a new, empty workspace on every
target. Its first run sends the whole git common dir and runs the whole setup (`npm ci` took
minutes in a recorded log). The setup skip of `DEVBOX_SETUP_INPUTS` cannot help, because the
workspace holds no key yet.

## 2. The decision

- **D1. A new workspace is seeded from a warm sibling.** After `ensure-workspace` and before
  the sync, the client sends a new gate verb, `seed`. When the workspace holds no checkout of
  the project yet, the host copies the home volume of a warm workspace that has the same owner
  (`devbox.machine` label) and holds the same project. The sync then sends only the
  difference, and the setup is skipped when the lock files equal the source's.
- **D2. A seed never copies a credential or a run's state.** It leaves out
  `/home/dev/.devbox-pgpassword`, the contents of `/home/dev/.ssh` and
  `/home/dev/.devbox/ledger/`. Section 3.3 says why each one.
- **D3. A seed copies only from an idle source.** The host takes the source's lane lock
  shared and without waiting. A source with a running gate is skipped, so a seed never copies
  a `node_modules/` that `npm ci` is rewriting.
- **D4. A seed is never a gate failure.** Every outcome is one line on stdout, and the run
  goes on. A host that does not know the verb answers exit 2 with `unknown verb`, and the
  client prints `==> seed: skipped, <target> predates seed` and prepares cold.
- **D5. The host admits on pressure.** Under `DEVBOX_ADMISSION=pressure`, the pool grants the
  head of its queue when the host is healthy (section 4.1). Tokens no longer decide
  admission. `DEVBOX_ADMISSION=tokens` keeps today's rule as the rollback switch.
- **D6. One admission at a time, then settle.** After a grant, the pool admits nothing else
  for `DEVBOX_ADMIT_SETTLE` seconds, so the new run's load shows in the pressure before the
  next decision. A host with no running job admits its head at once, whatever the pressure.
- **D7. The grant is a worker hint.** The granted count is `cores / (running jobs + 1)`,
  rounded down, at least 2, at most the run's `want`. It reaches the gate as `DEVBOX_TOKENS`,
  as a grant does today, so a runner that sizes its workers from it needs no change.
- **D8. Overload slows the newest runs, and never pauses one.** The pool writes `cpu.weight`
  by age: the oldest running gate gets the most weight and finishes first. No run is frozen,
  and the existing memory rules (`DEVBOX_MEMORY_HEADROOM` admission, `memory.high`, swap)
  stay as they are.
- **D9. No protocol change.** `seed` is a new verb. The `run` verb keeps its words, the probe
  line, `queue-estimate`, `snapshot` and `status` keep their formats, and the pool fills their
  token fields from the worker hints (section 4.4). The release is 3.4.0, a minor.

## 3. Part A: seed a new workspace

### 3.1 The verb

```
seed <slug> <machine-id> <project>
```

`devbox-gate` checks the slug and the project with `require_safe_name` and the machine id with
`require_machine_id`, then runs `sudo -n gate-root seed ...`. `gate-root` checks every word
again. The answer is one line on stdout and exit 0:

| Line | Means |
|---|---|
| `seed warm` | the workspace already holds `/home/dev/<project>/.git-common`. Nothing was copied |
| `seed copied <source-slug> <MiB> <seconds>` | the copy finished |
| `seed cold <reason>` | no source qualified, or the copy failed. `<reason>` is one of `no-source`, `sources-busy`, `disk`, `copy-failed` |

A `copy-failed` seed removes the copied paths again before it answers, so a half copy never
reaches the sync. Exit 1 is reserved for a host fault the line cannot carry, such as a
workspace that does not exist. The client reads exit 1 as `cold` too and prints the stderr.

### 3.2 The source

A source is a workspace container on the same host that:

1. carries the `devbox.machine` label equal to `<machine-id>`;
2. holds `/home/dev/<project>/.git-common` and `/home/dev/.devbox/setup/<project>.key` in its
   home volume, so its last setup passed;
3. is not `<slug>` itself.

The host tries the sources newest key file first, at most three of them. It takes each
source's `/run/devbox-locks/<source-slug>.lock` with `flock -s -n`. A busy source is skipped.
Two seeds may copy from one idle source at once, because both take the lock shared. A gate of
the source waits for the copy, because `gate-root`'s `lock` verb takes that file exclusively.

`disk` means the volume filesystem has less free space than twice the source's size. The
seed then copies nothing, and `devbox-runner gc-rescue` keeps its own rule.

### 3.3 What is copied

The copy runs in a throwaway helper container, `docker run --rm --network none` of the host's
workspace image on plain runc, with the source volume mounted read-only, the target volume
read-write and no host path. Host root never walks either tree. A workspace can plant a
symlink, or swap a directory for one while the copy runs, and as host root `cp` would then
follow it to a host file and copy that file into the target. Inside the helper the same link
resolves in the helper's own filesystem. The helper copies with `cp -a --reflink=auto` into a
stage directory inside the target home, and moves each entry into place by rename, so a failed
copy leaves the target as `ensure-workspace` left it. Then `chown -R dev:dev /home/dev` runs
inside the new workspace container, as `sync-finish` already does after each sync.

Every file is copied, the git packs included. A hard link between the two volumes fails with
`EXDEV`, because the helper mounts each volume separately and `link(2)` refuses two mounts even
on one filesystem. On a filesystem without reflink, such as ext4, a seed therefore
writes the source's full size.

| Left out | Why |
|---|---|
| `/home/dev/.devbox-pgpassword` | `ensure-workspace` already wrote the new workspace's own password. Its role check reads an existing file as "this role exists", so a copied file names the source's password for another role, and the next gate fails in the role step |
| the contents of `/home/dev/.ssh` | the image creates it empty, mode 0700. Anything a run left there is that run's |
| `/home/dev/.devbox/ledger/` | the ledger of a resumable gate. A copied ledger would make the new workspace resume the source's gate and skip tests it never ran |

Everything else is copied, the npm and uv caches included. The source and the new workspace
belong to one owner and one project, so they run the same code from the same lock files. A seed
never crosses owners, because rule 1 of section 3.2 reads the label that `gc` already trusts.

`node_modules/` and `.venv/` are copied, never linked. A test runner writes into its own
caches there in place (a vitest or vite cache, a `.pyc`), and a write through a hard link would
change the source's file too.

### 3.4 The client

`devbox-verify` sends `seed "$SLUG" "$MACHINE_ID" "$DEVBOX_PROJECT"` after the DSN check of
`ensure-workspace` and before `devbox_sync`, under the run file's `sync` phase. It prints the
answer as `==> seed: <rest of the line>`. RunPod and rented Hetzner paths do not call it: each
of those rentals holds one workspace.

## 4. Part B: admission on pressure

### 4.1 Healthy

The pool reads the host's idle CPU share and the `avg10` field of two pressure files on every
pass of its queue loop (`DEVBOX_POOL_POLL`, 2 s). The host is healthy when all of these hold:

| Reading | Rule | Host key, default |
|---|---|---|
| idle share of all cores, from the `cpu` line of `/proc/stat`, over the last 10 s | at least the limit | `DEVBOX_ADMIT_CPU_IDLE`, 25 |
| `/proc/pressure/memory`, `some` | below the limit | `DEVBOX_ADMIT_MEMORY_PRESSURE`, 5 |
| `/proc/pressure/io`, `full` | below the limit | `DEVBOX_ADMIT_IO_PRESSURE`, 10 |
| `MemAvailable` | today's `_memory_admits` | `DEVBOX_MEMORY_HEADROOM`, unchanged |
| running jobs | below `DEVBOX_MAX_JOBS` | unchanged |

**CPU is judged by idle cores, not by CPU pressure.** MEASURED 2026-11-15, over samples every
30 s on the hosts of one deployment: about one in seven samples at or above 20 % CPU `some`
pressure had fewer than half the cores busy, each one a host running a single gate. The kernel
weighs each CPU's stall time by that CPU's non-idle time, so a fork-heavy gate on a few cores
reads as pressure on the whole host. A CPU pressure limit would have refused a second run there
while most of its cores stood idle. The idle share counts every core. A queued pool process
keeps its own `/proc/stat` readings across its passes and takes the difference against the
reading closest to 10 s old, so the figure is as smooth as `avg10`. Its first pass, with no
earlier reading, reads twice, 1 s apart.

Across the same samples, average core use rose steadily with CPU pressure, and most cores were
busy once pressure passed about 20 %. An idle limit of 25 % stops admission near the point where
pressure started to rise.

The defaults stay open until proof P3 (section 8) sets them from the full sample window.
Each limit is a percentage from 1 to 100, and a value outside that range is refused by the same
rule `_capacity_take` applies to the pool's other keys. A host without `/proc/pressure` cannot
judge health: the pool prints `devbox-pool: no pressure readings, admitting on tokens` once and
runs the `tokens` rule, and `devbox doctor` reports the admission as `skipped`, never `ok`.

### 4.2 The admission

The queue stays FIFO and per host, and a run still waits on every eligible target and takes the
first grant. On each pass the head ticket is granted when:

1. no job runs on the host; or
2. the host is healthy, and the last grant is at least `DEVBOX_ADMIT_SETTLE` seconds old
   (host key, default 30).

Rule 1 keeps a host whose own services hold the pressure up from refusing every run. Rule 2's
settle time covers the burst a run makes once its preparation ends: the preparation of a cold
workspace is mostly rsync and package downloads, and its cores rise only when the tests start.
A settle time measured from the grant cannot see that rise when the preparation outlasts it,
and the idle and pressure limits then catch it on the next pass.

The `want` and `min` words of the `run` verb are still parsed and checked. `min` no longer
makes a run wait for a count of free tokens. `want` caps the worker hint.

### 4.3 The weight

At every grant and every release, under the pool lock, the pool writes `cpu.weight` of each
running workspace by its grant order: the oldest gets 1000, each newer one half the one before
it, and none below 100. CPU weight acts only when cores are short, so on a calm host it changes
nothing. Under contention the oldest run keeps its pace and the newest ones slow down.
`DEVBOX_CPU_LIMIT=1` still writes `cpu.max` from the grant, now the worker hint.

### 4.4 The fields that keep their format

| Field | Fills it with |
|---|---|
| `grants/<pid>` and the grant record of `snapshot` | the worker hint |
| the held and total of the probe line and of `status` | the sum of the running hints, and the host's core count |
| the verdict of `queue-estimate` | `now` when rule 1 or rule 2 of section 4.2 would grant a ticket at the head now; `wait` with the simulated seconds otherwise; `never` only when `min` exceeds the core count |

`_simulate_queue` keeps its model, with the core count as the total and each queued run at its
future hint, so an estimate stays a number of seconds.

## 5. What this does not do

- **No pause.** A frozen gate keeps its rows and advisory locks in the shared Postgres, so
  other gates block behind it. Its broker heartbeats and its tests' own timeouts fire while it
  is frozen. A frozen cgroup frees no memory, and memory is the resource that kills a gate.
  D8's weight slows a run without any of these.
- **No per-project measurement and no change to any consumer's config.** `DEVBOX_WANT_TOKENS`
  becomes an optional cap on the worker hint.
- **No shared package cache across workspaces.** A cache volume mounted into every workspace
  is one directory that every owner's tests can write. A copy from a sibling of the same owner
  gives the same warm cache and keeps that boundary.
- **No seed for the docker feature's inner volume** (`ws-<slug>-docker`). Sysbox refuses one
  such volume in two containers, and its images are pulled again on first use.
- **No removal of the token keys.** A later major removes `DEVBOX_WANT_TOKENS`,
  `DEVBOX_MIN_TOKENS` and `DEVBOX_TOTAL_TOKENS` once every host runs `pressure`.
- **No answer yet for a sync** that ran for many minutes outside any grant. It is a
  separate fault and needs its own investigation.

## 6. Protocol and version

- `lib/devbox-lib.sh`: `pool_may_grant` keeps its token rule for `DEVBOX_ADMISSION=tokens`.
  The pressure rule is the pool's own, because only the host reads `/proc/pressure`. A new
  function keeps the protocol.
- `DEVBOX_PROTOCOL_VERSION`: unchanged. `seed` is a new verb, and no answer of an existing verb
  changes its format.
- `VERSION`: 3.4.0. A consumer bumps its pin to get the `seed` call. A 3.4.0 client against a
  3.3 host prepares cold and prints the skipped line of D4. Part B takes effect when a host is
  redeployed, for every client.
- `server/install.sh` records `DEVBOX_ADMISSION`, `DEVBOX_ADMIT_SETTLE` and the idle and pressure
  limits in `/etc/devbox/config`, beside the other pool keys.

## 7. Risks

- **A run waits behind pressure that devbox did not cause.** A host whose own services hold
  the CPU pressure over the limit admits one run at a time (rule 1). `devbox status` shows the
  host's pressure, so the cause is visible.
- **Overcommit.** Two runs admitted 30 s apart can both burst after their preparation. The
  weights of D8 keep the older one on pace, the memory rules are unchanged, and the next
  admission waits for the pressure to fall.
- **A seed copies a broken tree.** A source whose last setup passed and whose checkout a
  later sync broke is still a source. The sync with `--delete` and the setup key comparison
  repair the copy, as they repair any warm workspace.
- **A seed fills the disk.** The `disk` rule of section 3.2 refuses below twice the source's
  size, and every seeded workspace is one that the cold path would have filled anyway.

## 8. Proofs before the deploy

| ID | Proof | Pass |
|---|---|---|
| P1 | copy the home volume of a real workspace by section 3.3 on a host, and time it | under 60 s, and the next gate's setup prints `skipped` |
| P2 | run one burst of real gates from new worktrees on one host under `tokens`, then the same burst under `pressure` | a lower wall clock for the whole burst, and no gate killed for memory |
| P3 | sample every host's pressure, load, free memory and pool state every 30 s across real use, and set the defaults of section 4.1 from it | this section records the sample window, the pressure at which runs queued under tokens, and the defaults chosen |

### 8.1 P1, MEASURED 2026-11-15

On a VPS host with ext4 under `/var/lib/docker`, an idle workspace's home volume of a few GiB
and tens of thousands of files was copied by section 3.3 into a scratch directory on the same
filesystem, then removed. The first copy, with the source's pages not in the page cache, took
several minutes. The second, cached, took well under a minute, most of it in `node_modules/`,
the rest in the git common dir and the npm cache; the `chown -R` took about a second.

P1's bound of 60 s holds only for a source whose files are cached, and the usual source is the
workspace of the newest gate of that project. An uncached copy is bound by the disk's read
speed, and still costs less than the path it replaces: the upload of the git common dir from
the laptop, then a full `npm ci`. On ext4, `cp --reflink` cannot make the copy free. A tar pipe
was slower than `cp -a`.

### 8.2 P3, MEASURED 2026-11-15

The hosts of one deployment, running `tokens` with `DEVBOX_CPU_LIMIT=0`, were sampled every
30 s for about two hours: the busy cores over 2 s from `/proc/stat`, the three
pressure files, the load, `MemAvailable` and the pool's snapshot. The rule of section 4.1 with
the defaults 25 % idle, 5 % memory `some` and 10 % io `full` was replayed against every sample.

- Of the samples with every token held, the rule admits in about half: those hosts had idle
  cores.
- Of the samples with a run in a queue, it admits in about a third; the rest were on a host
  whose cores were more than 75 % busy.
- In the other direction, it refuses a share of the samples in which tokens were free. Most of
  those were on a host that swapped, which the token count cannot see; the rest were hosts
  whose cores were more than 75 % busy.
- The io limit refused a few samples and is kept.

The defaults of section 4.1 stand as measured: `DEVBOX_ADMIT_CPU_IDLE=25`,
`DEVBOX_ADMIT_MEMORY_PRESSURE=5`, `DEVBOX_ADMIT_IO_PRESSURE=10`. P2, a burst of real gates under
each rule, is still open and needs a deployed host.

The same samples hold a fault this spec does not fix. For several minutes a run queued on a
host whose cores were mostly busy, while other hosts stood nearly idle. The late-binding queue
joins every eligible target, so that run did not list the idle hosts, skipped them at selection,
or came from a client older than that queue. Neither rule can admit a run on a host it never
asked. `docs/specs/2026-11-15-rejoin-skipped-targets-design.md` takes it up.

## 9. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| D1 | a new workspace of an owner and project that has a warm idle workspace on the host is seeded from it before the sync | `tests/test-seed.sh` seeds a fake volume pair and finds the checkout, `node_modules/` and the setup key copied, and `seed copied` | merged |
| D1a | the first gate on a seeded workspace skips its setup when its lock files equal the source's | a real gate from a new worktree prints `==> seed: copied` and `==> setup: skipped` | proven |
| D2 | a seed never copies the Postgres password, the contents of `.ssh` or the ledger | `tests/test-seed.sh` puts all three in the source and finds none in the target, and the target's own password unchanged | merged |
| D3 | a seed skips a source whose lane lock is held, and two seeds copy from one idle source at once | `tests/test-seed.sh` holds the lock and finds `sources-busy`, then runs two seeds and finds both `copied` | merged |
| D4 | a seed that fails, or a host without the verb, leaves the run to prepare cold with one line | a test fakes exit 2 `unknown verb` and finds `==> seed: skipped` and the gate running | merged |
| D4a | a failed copy leaves no copied path in the target | a test makes `cp` fail half way and finds the target as `ensure-workspace` left it | merged |
| D5 | under `pressure` the head ticket is granted while the host is healthy, whatever tokens are free, and refused while the idle share is below its limit or a pressure limit is exceeded | `tests/test-pool-pressure-jobs.sh`, `tests/test-pool-pressure-cpu.sh` and `tests/test-pool-pressure-memory-io.sh` point the pool at fake `/proc/stat` and pressure files and finds a grant past the token total, then a refusal at each limit, and a grant at high CPU pressure with idle cores | merged |
| D5a | `tokens` keeps today's rule, and a host without pressure files falls back to it with one line | the existing pool tests pass under `tokens`, and a case without the files finds the line | merged |
| D6 | after a grant nothing else is admitted for `DEVBOX_ADMIT_SETTLE` seconds, and an empty host admits at once | `tests/test-pool-pressure-grants.sh` queues two tickets on a healthy host and finds the second granted only after the settle time; a second case finds a grant under high pressure with no job running | merged |
| D7 | the grant and `DEVBOX_TOKENS` equal `cores / (jobs + 1)`, at least 2, at most `want` | `tests/test-pool-pressure-grants.sh` with a fake core count | merged |
| D8 | the oldest running workspace has the highest `cpu.weight`, halving per newer grant, never below 100 | `tests/test-pool-pressure-grants.sh` reads fake cgroup files after three grants and a release | merged |
| D9 | `DEVBOX_PROTOCOL_VERSION` is unchanged, `VERSION` is 3.4.0, and the probe line, `snapshot` and `status` parse as before | `tests/test-version-agreement.sh` and the existing probe and status tests | merged |
| R1 | `seed` is a verb in both `devbox-gate` and `gate-root`, each word checked twice | `tests/test-gate-dispatch.sh` has a case for it, with a refused word | merged |
| R2 | `queue-estimate` answers `now`, `wait` or `never` by section 4.4 under `pressure` | `tests/test-pool-queue.sh` | merged |
| R3 | `server/install.sh` records the admission keys | a new `tests/test-install-admission.sh` reads them | merged |
| R4 | `devbox doctor` reports the admission rule and the pressure readings, `skipped` without them | a doctor test | merged |
| R5 | `README.md`, `packaging/client/README.md` and `docs/pool.md` describe the seed and the pressure admission, and the README's token sections say what tokens still do | a reviewer reads the sections | merged |
| R6 | the `AGENTS.md` layout table names the `seed` verb and the pressure admission | a reviewer reads the table | merged |
| R7 | P1, P2 and P3 are run and their figures recorded in section 8, dated | section 8 holds the results | built |
| R8 | every host runs 3.4.0 with `pressure`, and a gate from a new agent worktree shows `seed: copied` | `devbox doctor` from a consumer, and that gate's log | proven |
| A1 | a main checkout's workspace is a seed source, so a project's first worktree starts warm; asked by the operator on 2026-11-15 after a live test found every first worktree cold | `tests/test-seed.sh` seeds from a source with a real `.git` directory and finds the git data at `.git-common` in the target | merged |
| A2 | under `pressure`, `DEVBOX_MAX_JOBS` does not cap running jobs, and `tokens` keeps the cap; asked by the operator on 2026-11-15; reversed by the operator on 2026-11-16, after a host ran more gates than its limit, so the cap holds under both rules from 4.1.4 | `tests/test-pool-pressure-jobs.sh` grants past the job cap on a healthy host, and the token tests still find the cap | merged |
| A3 | a cancel is reported as a cancel, never as a watchdog stop, and an older client still exits 14 on it; asked by the operator on 2026-11-15 | the cancel tests find the cancel line, and a test runs the old client's match on the new output | merged |
| A4 | under `pressure`, the client's queue line names what decides admission, not token counts, and target choice follows the host's verdict; asked by the operator on 2026-11-15 as the first step to remove tokens | a client test of the queue line against a pressure host's answer | merged |
