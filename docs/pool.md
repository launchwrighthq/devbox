# The token pool

Several gates share one host. `server/bin/devbox-pool` decides which gate runs now and which
one waits. This document says what a token is, how a job is admitted, how the queue moves and
how long a wait is expected to be, how a run waits on several hosts at once, and what the
client does when the wait is too long.

A host admits on one of two rules, `DEVBOX_ADMISSION` in `/etc/devbox/config`. `pressure`, the
default since 3.4.0, admits on the host's own idle cores and its memory and I/O pressure
(section 3.2).
`tokens` admits while the tokens a run asks for are free, the rule before 3.4.0, and stays as
the rollback switch. Sections 1 and 1.1 describe tokens as the `tokens` rule uses them; under
`pressure` a grant is a worker hint, and section 3.2 says what that changes.

## 1. Tokens

A token is a reservation of CPU. From the grant to the release, each token is also one core
of a CPU limit (section 1.1). A project asks for `DEVBOX_WANT_TOKENS` in `.devbox/config.env`, and accepts as
few as `DEVBOX_MIN_TOKENS`. Both keys are optional: unset, the client asks a pressure host for
its core count and a token host for half its total, with a floor of 2 (the client's
`join_want`). The pool grants a count, and `devbox-pool run` exports it to the
gate as `DEVBOX_TOKENS` and `PYTEST_WORKERS`, so the gate sizes its own worker count from what
it got.

The host holds two numbers:

| Key | Default | Meaning |
|---|---|---|
| `DEVBOX_TOTAL_TOKENS` | `nproc` | how many tokens exist at once |
| `DEVBOX_MAX_JOBS` | 3 | how many jobs may run at once, under either admission rule (section 3.2) |

The deployment config sets both, `server/install.sh` records them in `/etc/devbox/config`, and
the pool reads that file. The environment wins over the file, so an operator who runs the pool
by hand beats a line a provision wrote months ago. The file wins over `nproc`, which describes
only the hardware.

**A key is real when a program reads it and a test proves the read.** A capacity key once sat
in the deployment config while nothing on the host read it, and the total fell through to
`nproc` on every host whatever the config said. `devbox-pool status` names where its total came
from, so a reader sees whether the config took effect.

**The pool imports exactly two names from the config, in a subshell.** `DEVBOX_TOKENS` also
names one job's grant inside that job. A pool command started inside a granted job would read
its own grant as the whole pool's total and over-grant from there.

**A bad value stops the pool, never weakens it.** Both values must be positive integers with
no leading zero and at most nine digits. A word makes `[ -ge ]` answer false, which reads as
"does not fit yet", so every acquire would wait out its deadline while the pool reported a
limit that is really off. A leading zero is read by bash as octal, so `016` would run a
14-token pool. Zero grants nothing, ever. Each case exits 2 and names the file to edit.

**A queued run re-reads its capacity on every pass of its wait.** A run once kept the job limit
it read at start after an operator raised `DEVBOX_MAX_JOBS`, and only the head of the queue may
take tokens, so every run behind it waited with free slots and idle CPU. The pool now stats
`/etc/devbox/config` on each pass and reads it again when its inode, size or mtime moved. A
changed value applies from that pass, with one line on stderr that names the old and new value.
A value that start-up refuses, or a file that does not parse, does not end a queued run: the
run keeps its last good values, says so once, and goes on queuing.

### 1.1 A token is a reservation and a CPU limit

A gate waits on its database, on subprocesses and on the disk, and its critical path often has
a single-threaded stage. Reservations commonly run several times above the CPU the gates use.
Two gates have reserved every token of a host while its load average sat near a quarter of its
core count, and a third job waited on the token count alone.

So `devbox-pool status` prints the load average from `/proc/loadavg` under its first line and
says that the first line is a reservation. A full pool is not a busy machine. An operator
sets `DEVBOX_TOTAL_TOKENS` from the ratio of reservation to load when gates run, rather than
from `nproc`.

Before protocol 3 a token limited nothing. Every workspace container on one host read `max` in
its `cpu.max`. A gate used up to nearly twice its granted tokens in cores, and
a host with a full pool ran at a load average of about twice its core count. A gate's duration
then depended on its neighbours as much as on its grant, and the queue estimate of section 4
rests on those durations.

So a grant is now also a ceiling of cores. The pool writes it into the workspace container's
cgroup v2 files, as root, at the directory `container_cgroup_dir` in the library finds
(`system.slice/docker-<id>.scope` or `docker/<id>` under `/sys/fs/cgroup`):

| When | `cpu.max` | `cpu.weight` |
|---|---|---|
| the grant | the granted tokens in cores, `<granted x 100000> 100000` | `100 x granted`, at most 10000; under `pressure`, the weight by age of section 3.6 |
| the release, an abort, the prep limit (section 5.1) | `DEVBOX_IDLE_CPUS` cores | 100 |
| a new container, from `ensure-workspace` | `DEVBOX_IDLE_CPUS` cores, or the grant's limit when a live grant names that container | 100, or the grant's weight |

- **The preparation is inside the limit.** The sync and the setup run under the grant (section
  5), so they are limited and counted as the gate is. A held run writes the limit again on
  every poll until `go`, so a container that `ensure-workspace` creates after the grant gets
  the grant's limit and not the idle one.
- **A grant of 0 tokens is limited as 1 core.** A partial grant can hand out 0 when the min is
  0, and `cpu.max` refuses a quota below 1000 and `cpu.weight` refuses 0.
- **Only the workspace container is limited.** The shared Postgres, the broker and the host's
  own services get nothing from this rule.
- **A dead holder's limit comes back.** The grant's meta file names the container
  (`container-id`), and `_reap` writes the idle limit back when the holder is gone. A write that
  fails there is not lost: `devbox-runner reconcile` check 6 writes the idle limit back on any
  workspace whose `cpu.max` is above it and that no grant names, under `--restore-limits`, which
  the watchdog passes.
- **A limit that cannot be set is named.** A host without cgroup v2, or a container whose
  cgroup directory the pool cannot find or write, runs the gate without a limit. The run prints
  `devbox-pool: no CPU limit for <slug>: <reason>` once, and `devbox doctor` reports the CPU
  limit of that target as `skipped`, never `ok`. A limit that silently does nothing is the
  failure this rule exists to remove.
- **A gate that used more cores than its tokens runs slower.** Its project raises
  `DEVBOX_WANT_TOKENS` to the cores the gate uses, and the pool then counts those cores.
- **The total is the operator's.** On a host where `DEVBOX_TOTAL_TOKENS` is above the core
  count, the sum of the limits can pass the core count, and the weights then share the CPU in
  proportion to the grants.

| Key, in `/etc/devbox/config` | Default | Meaning |
|---|---|---|
| `DEVBOX_CPU_LIMIT` | 1 | 1 writes the limit at each grant. 0 writes `max` at each grant, and reconcile writes `max` over every other `cpu.max` it finds, the operator's way to run a gate the limit makes too slow before its project raises its tokens. Writing nothing left each workspace at the idle limit of its last release |
| `DEVBOX_IDLE_CPUS` | 1 | the cores a workspace may use outside a grant, such as a broker a test started and never stopped |

A `DEVBOX_CPU_LIMIT` other than 0 or 1, or a `DEVBOX_IDLE_CPUS` that is not a positive whole
number, stops the pool with exit 2 and names the key. A typo read as "no limit" while every
line still says the limit is on is the failure section 1 refuses for the capacity keys.

## 2. Memory admission

`DEVBOX_MAX_JOBS` is a worst case: the host's RAM divided by the per-workspace cap
(`DEVBOX_WORKSPACE_MEMORY`), which assumes every running gate has grown to its cap. Gates seldom
do. Three gates holding about half their cap each read as a full pool, and a fourth waited
while a third of the tokens sat unused and the CPU was mostly idle.

So under `tokens` the job count stays as a CEILING, and under either rule the pool also asks
the machine each time it grants: is a fixed headroom free beyond a reserve?

```
MemAvailable - DEVBOX_MEMORY_RESERVE >= DEVBOX_MEMORY_HEADROOM
```

| Key, in `/etc/devbox/config` | Default | Meaning |
|---|---|---|
| `DEVBOX_MEMORY_RESERVE` | `6g` | what everything that is not a gate keeps: the OS, docker, the shared Postgres and broker |
| `DEVBOX_MEMORY_HEADROOM` | `12g` | the free memory a new job must find beyond the reserve. 12g is a round default, and a deployment sets it to the peak of its own gates |

- **`MemAvailable`, not `MemFree`.** The kernel's estimate of what a new workload can have
  counts the page cache it would evict. On a host with a warm cache, `MemFree` can read a small
  fraction of `MemAvailable`, and a gate is served by the second.
- **No cap, no ramp and no estimate in the rule.** The host reads one number at the grant, and
  the operator sets the other two. Before protocol 3 the rule charged every new job the full
  per-workspace cap, and every job younger than `DEVBOX_MEMORY_RAMP_SECONDS` a
  `DEVBOX_MEMORY_RAMP_ESTIMATE` on top, so a young job's memory counted twice: as its ramp, and
  in `MemAvailable`. MEASURED with that rule: one host refused a job with three quarters of a
  cap free beyond the reserve and the ramp while its CPU ran at under a third. It admitted two
  thirds of its job limit, and two thirds of its tokens could not be granted. Across every host
  the median lifetime peak of a workspace was between a sixth and three quarters of the cap.
  Both ramp keys are gone: the pool reads neither, and `server/install.sh` records neither.
- **The burst the ramp guarded against now pages.** A gate starts small: its workers import,
  fork and fill their caches over minutes, so every job admitted in the same few minutes reads
  the same free RAM. A host with no swap has run out of RAM that way, and the kernel killed test
  workers in several workspaces and the shared broker. One gate that lost its workers then hung
  for hours. That guard is now sections 2.1 and 2.2: every host has swap, and every workspace has
  a soft limit below its cap, so the same burst pages and slows the gates that grew instead of
  killing a process. The incident comment stays in `devbox-pool`, beside the rule that replaced
  the ramp.
- **It only ever narrows.** A job must pass both the count and the memory rule. A host that
  cannot read `/proc/meminfo`, or whose headroom is not a size the pool reads, behaves as the
  count alone made it, and `devbox-pool status` names both cases.
- **The first job is always admitted.** Refusing every gate turns a busy host into an idle one
  that nobody can use, and that one job is still bounded by its own cgroup.

`devbox-pool status` prints the memory reading beside the counts, so a reader who meets a full
job count and a queue sees which of the two rules refused:

```
       memory: 40.0G available, 6.0G reserved, a job needs 12.0G headroom, swap 1.0G in use of 16.0G, so the next job fits
```

### 2.1 Swap on every host

`server/install.sh` gives the host `DEVBOX_SWAP_SIZE` of swap, so a memory peak is paged to
disk and the gate slows down instead of losing a process.

1. A host whose active swap is already at least that size keeps its own, and install adds
   nothing.
2. Otherwise install creates `/swapfile-devbox` at mode 0600, runs `mkswap` and `swapon`, and
   adds it to `/etc/fstab`, so it survives a reboot. A smaller `/swapfile-devbox` from an
   earlier install is turned off and replaced.
3. It writes `vm.swappiness=10` to `/etc/sysctl.d/90-devbox-swap.conf` and applies it, so the
   kernel pages only under pressure and keeps a gate's working set in RAM until then.
4. A swap file that would take the root filesystem to `DEVBOX_RESCUE_TRIGGER_PCT` or past it is
   refused with `provision: FAILED: <reason>` and exit 1, and the reason names
   `DEVBOX_SWAP_SIZE`. A host whose disk is that full would otherwise start `gc-rescue`
   evictions because of its own swap.
5. `DEVBOX_SWAP_SIZE=0` adds no swap. It is the operator's choice, and `devbox doctor` reports
   that target's swap as `skipped`, never `ok`.
6. A `swapon` that fails ends the install with `provision: FAILED` and the reason. A host
   without the swap it was told to have must not report a green install.

A workspace can use swap with no container option: the runner sets `--memory` and no
`--memory-swap`, and docker then allows a container as much swap as its memory limit.

### 2.2 A soft limit per workspace

| cgroup file | Value | What the kernel does past it |
|---|---|---|
| `memory.high` | `DEVBOX_WORKSPACE_MEMORY_HIGH`, default 90 % of `DEVBOX_WORKSPACE_MEMORY`, rounded down to 64 KiB | throttles that workspace's allocations and pages its memory out. Nothing is killed |
| `memory.max` | `DEVBOX_WORKSPACE_MEMORY`, the cap | kills a process in that workspace, as before |

- **Docker has no flag for `memory.high`.** `--memory-reservation` sets `memory.low`, a floor. So
  `ensure-workspace` writes `memory.high` into the container's cgroup after `docker run`, and
  reconcile check 6 writes it again on any workspace whose value differs, which covers a
  container docker re-created after a reboot. The value is rounded to 64 KiB because the kernel
  keeps whole pages, and a value it reads back cut to the page size would differ on every pass.
- **One greedy gate slows itself.** It pays for its own peak in page-outs, and its neighbours
  keep their RAM. The kill at `memory.max` stays, because a gate that grows without end must
  still end.
- **A limit that cannot be set** prints `devbox-runner: no soft memory limit for <slug>:
  <reason>`, the workspace runs without it, and `devbox doctor` reports it as `skipped`.
- `server/install.sh` refuses a `DEVBOX_WORKSPACE_MEMORY_HIGH` above the cap, because a soft
  limit above the kill limit never throttles anything.

### 2.3 What the operator watches

Swap use and memory pressure are the signals now. `devbox-pool status` prints swap in use
beside `MemAvailable`, and the `devbox status` target line ends with `swap <used>/<total>` while
swap is in use, or `no swap` on a host with none. The watchdog's health line reads
`degraded swap <pct>%` when swap in use passes `DEVBOX_HEALTH_SWAP_MAX_PCT` of the swap, and
`degraded swap unreadable` when `/proc/meminfo` has no swap figures. Clients send no new gate to
a degraded host until it recovers. A host that keeps paging is a host whose headroom is too low
for its gates, and the fix is the operator's: a larger headroom, fewer jobs, or more RAM.

| Key, in `/etc/devbox/config` | Default | Meaning |
|---|---|---|
| `DEVBOX_SWAP_SIZE` | `16g` | the swap install gives the host; 0 adds none |
| `DEVBOX_WORKSPACE_MEMORY_HIGH` | 90 % of `DEVBOX_WORKSPACE_MEMORY` | each workspace's `memory.high` |
| `DEVBOX_HEALTH_SWAP_MAX_PCT` | 50 | the percent of the swap in use past which the host is `degraded` |

### 2.4 What the pool does not know about memory

Tokens come from one pool for the host, and the memory cap applies per container. A project
sets its token ask from a timing curve, and a deployment sets the cap from the host's RAM.
Nothing compares the two. A gate that forks one test worker per token inside a container too
small for that many workers gets a worker killed by the kernel. `devbox verify` reports that
as exit 7 (section 7), and `devbox doctor` prints the cap divided by the token ask, in MB per
worker. `docs/TODO.md` records what a per-worker memory declaration would cost.

## 3. The queue

### 3.1 State

All state is under `$DEVBOX_POOL_DIR`, which defaults to `/run/devbox-pool`:

```
lock                       the flock target of every read-modify-write
grants/<pid>               one file per running job: its token count, and nothing else
meta/<pid>                 "<starttime> <granted epoch> <slug>", then lines keyed by their first word:
                           "max-seconds <N>", "container <ws-name>", "container-id <64 hex>", "go <epoch>"
queue/<seq>.<pid>          a FIFO ticket: "<want> <min> <slug>", then "starttime <N>" and "run <run id>"
history/<slug>             up to 20 finished durations, newest last
stopped/<pid>.<starttime>  why the watchdog stopped that run
```

`grants/` holds one integer per file and nothing else, because `pool_held` in the shared
library sums every file there. A bookkeeping file parked in `grants/` would count as somebody's
tokens, and the pool would under-allocate for the rest of its life. So every other record is a
sibling directory.

The slug of a meta file and a ticket is the HISTORY slug, `--label`: lane 1's slug, whichever
lane the run holds (section 5.2). `container` names the lane's own workspace, and `container-id`
is the id the CPU limit went to. `go` is the moment the client started the gate (section 5.1).
`run` is the client's name for one run, `<machine id hash>.<client pid>`, which it sends to
every target it queues on, and `devbox status` joins one run's tickets on several targets by it.

Every line after the first sits on a line of its own, never as a fourth field. The slug may be
empty, and `read` folds the two spaces around an empty field into one, so a fourth field would
reach every first-line reader as the slug. Every reader finds a later line by its first word and
never by its position, because which lines exist depends on the run, and `go` arrives minutes
after the others.

### 3.2 Who is admitted

Only the HEAD of the queue may be granted. That stops a stream of small jobs starving a large
one. On a drained host nobody is granted, under either rule (section 3.7).

**Under `DEVBOX_ADMISSION=tokens`** a grant needs a free job slot, the memory rule of section 2,
and either the full want or, after the head has waited `DEVBOX_MIN_WAIT` (60 seconds), whatever
is free when that is at least its min.

**Under `DEVBOX_ADMISSION=pressure`**, the default, the head is granted on a pass when:

1. no job runs on the host; or
2. fewer than `DEVBOX_MAX_JOBS` jobs run, the host is healthy, the newest running grant is
   at least `DEVBOX_ADMIT_SETTLE` seconds old, and the head has queued for its busy wait.

Healthy is all of these, read on every pass of the queue loop (`DEVBOX_POOL_POLL`, 2 s):

| Reading | Rule | Host key, default |
|---|---|---|
| idle share of all cores, from the `cpu` line of `/proc/stat`, over about the last 10 s | at least the limit | `DEVBOX_ADMIT_CPU_IDLE`, 25 |
| `/proc/pressure/memory`, `some` avg10 | below the limit | `DEVBOX_ADMIT_MEMORY_PRESSURE`, 5 |
| `/proc/pressure/io`, `full` avg10 | below the limit | `DEVBOX_ADMIT_IO_PRESSURE`, 10 |
| `MemAvailable` | the memory rule of section 2 | `DEVBOX_MEMORY_HEADROOM` |

MEASURED with `DEVBOX_CPU_LIMIT=0`: the share of tokens granted ran far above the share of
cores in use. Hosts held every token, with a run queued, while most of their cores stood idle;
most of the large grants were still in `npm ci` or rsync; and one small grant used several
times its token count in cores. A token is a number each project guesses once in
`DEVBOX_WANT_TOKENS`, and with the CPU limit off it caps nothing, so it was wrong in both
directions. Memory pressure names a shortage a token count cannot see: on a host whose load
average read calm, a small memory pressure, with swap in use, was the one figure that named it.

**CPU is judged by idle cores, never by CPU pressure.** MEASURED over samples every 30 s: about
one in seven samples at or above 20 % CPU `some` pressure had fewer than half the cores busy,
each one a host running a single gate. The kernel weighs each CPU's stall time by that CPU's
non-idle time, so a fork-heavy gate on a few cores reads as pressure on the whole host, and a
CPU pressure limit would have refused a second run there while most of its cores stood idle. The idle
share counts every core: idle plus iowait over all time, from the difference of two readings
of the aggregate `cpu` line of `/proc/stat`. A queued pool process keeps its own readings
across its passes, in memory and never in a file, and takes the difference against the kept
reading closest to 10 s old and at least 2 s old, so the figure is about as smooth as `avg10`.
Its first pass, with no such reading, reads twice, 1 s apart, outside the pool lock. A
`/proc/stat` that cannot be read, or that does not move between two readings, makes that pass
not healthy; it never sends the host back to tokens, which only a missing `/proc/pressure`
does.

- **The job limit holds.** `DEVBOX_MAX_JOBS` caps the running jobs under `pressure` too. In a
  live test on 2026-11-15 the job limit and the idle share refused the same tickets, so every release
  before 4.1.4 left the limit out under `pressure`. MEASURED later: a host ran more gates than its
  limit. A gate in `npm ci` or rsync leaves its cores idle, so each new gate found the host
  healthy, and minutes later all of them ran their tests at once with every core busy. A
  reading taken at grant time cannot see load that a running gate has not reached yet. A pool
  of 4.1.3 or earlier writes `-` where a line carries the job limit under `pressure`, and the
  probe line then carries `-` for its whole jobs field. Every client of major 4 reads both.
- **Rule 1 keeps a host usable.** A host whose own services hold the pressure up would
  otherwise refuse every run. One job is still bounded by its cgroup.
- **The settle time is one admission at a time.** The new run's load shows in the pressure
  before the next decision. It is read from the granted epoch of every `meta/<pid>`, never from
  a timestamp of its own: a run takes the first grant of the targets it waits on and aborts the
  rest within seconds, and a timestamp would hold such a host for the whole settle time after a
  grant that never ran. A grant with no readable meta file has an unknown age and is left out;
  the idle and pressure limits still judge the load it makes.
- **A busy host waits by its free cores.** A run waits in the queue of every eligible target
  and takes the first grant. MEASURED on 2026-11-16: gates landed on a crowded host that granted
  first at a short idle moment, while another host had most of its cores free, and ran two to
  three times slower than they would have there. So with a job running, the head is granted only
  once it has queued, since its ticket's arrival, for its busy wait:

  ```
  free    = the idle share of the pass x the core count, rounded down
  missing = max(0, want - free)
  wait    = DEVBOX_ADMIT_BUSY_DELAY x missing / want, in whole seconds, rounded down
  ```

  A host with the run's whole want free waits 0 seconds, and one with no core free waits the
  whole delay, so among busy hosts the freest grants first and the run takes that grant. The
  idle share is read again on every pass, so the wait shrinks as the host frees cores and grows
  as its load rises. It overlaps the settle time and every other wait, and rule 1 never waits.
  No host is named, and no host refuses a run it would grant: it grants it later. A host that is
  a project's only target gains nothing and loses up to one delay, so its operator sets
  `DEVBOX_ADMIT_BUSY_DELAY=0`, which is the rule before the wait. `devbox-pool admission`, the
  `doctor` line and `devbox-pool status` name the delay, the free cores, the head's want and its
  wait left.
- **A reading that fails on a pass is not healthy.** The pass refuses, and rule 1 still grants
  on an empty host.
- **I/O is judged by `full`.** A gate's own rsync and `npm ci` keep `some` I/O pressure up while
  the host still serves every other run. `full` means every runnable task waited.
- **A host without pressure readings admits on tokens.** A kernel without PSI, or booted with
  `psi=0`, has no `/proc/pressure` or answers every read with an error. The pool then runs the
  `tokens` rule, prints `devbox-pool: no pressure readings, admitting on tokens` once per run,
  `devbox-pool status` names the rule, and `devbox doctor` reports the admission as `skip`.
- **The grant is a worker hint.** The granted count is the host's cores divided by the running
  jobs plus this one, rounded down, at least 2 and at most the run's want. It is written to
  `grants/<pid>` and reaches the gate as `DEVBOX_TOKENS` and `PYTEST_WORKERS`, as a grant always
  did, so a runner that sizes its workers from it needs no change. `DEVBOX_CPU_LIMIT=1` writes
  it as the cores of `cpu.max`.
- **`want` and `min` are still checked.** `want` caps the hint. `min` no longer makes a run wait
  for free tokens, and a min above the core count makes `queue-estimate` answer `never`.
- **The total is the core count.** `nproc` on the host. `DEVBOX_TOTAL_TOKENS` is not read under
  `pressure`. The held and total of `devbox-pool status`, of the probe line and of the `status`
  verb are the sum of the running hints and the core count, in the same formats as before.

| Key, in `/etc/devbox/config` | Default | Refused |
|---|---|---|
| `DEVBOX_ADMISSION` | `pressure` | anything but `pressure` or `tokens` |
| `DEVBOX_ADMIT_SETTLE` | 30 | anything but a whole number of seconds from 1, with no leading zero |
| `DEVBOX_ADMIT_BUSY_DELAY` | 60 | anything but a whole number of seconds from 0, six digits at most, with no leading zero |
| `DEVBOX_ADMIT_CPU_IDLE`, `DEVBOX_ADMIT_MEMORY_PRESSURE`, `DEVBOX_ADMIT_IO_PRESSURE` | 25, 5, 10 | anything but a whole percent from 1 to 100, with no leading zero |

A refused value stops the pool with exit 2 and names the key and where it came from, for the
reason section 1 gives for the capacity keys. A queued run reads all six again with the
capacity when `/etc/devbox/config` changes, keeps its last good value over a refused one, and
says on stderr when its rule changes. The limits are placeholders until proof P3 of
`docs/specs/2026-11-15-prep-throughput-design.md` sets them from sampled figures.

`seq` is `date +%s%N`, so tickets sort numerically into arrival order, and the first ten digits
are the second the ticket was made.

### 3.3 Bounds on the wait

| Bound | Default | What happens |
|---|---|---|
| `DEVBOX_POOL_DEADLINE` | 3600 s | the pool removes its ticket and exits 75. It is far above any real wait, so an error nobody foresaw cannot spin forever |
| `--max-wait <seconds>` | none | the caller's own ceiling. The pool removes its ticket and exits 75, and the wrapped command never runs |
| a lost ticket | none | the ticket is gone and cannot be written again (section 3.5). The pool prints `devbox-pool: lost its queue ticket ...` and exits 78, and the wrapped command never runs |
| `DEVBOX_HOLD_PREP_SECONDS` | 900 s | a held grant whose client sent no `go` in time (section 5.1). The pool releases the grant, prints `devbox-pool: released the grant: no go within <N>s` and exits 80, and the wrapped command never runs |

75 is `EX_TEMPFAIL` from `sysexits.h`. `devbox-pool run` hands back the wrapped command's own
exit status, so any small code collides with a gate's: a test runner uses 1 to 5. A gate that
returns exactly 75 is far less likely, and `docs/TODO.md` records the residual collision. 78 is
`EX_CONFIG`, and the client reads it as a lost ticket only beside that line, so a gate's own 78
keeps its code. 80 is a code of the pool's own beside 75, 78 and 79, for the same reason, and
the client reads it as the prep limit only beside its line.

### 3.5 A ticket that is gone

A waiter takes tokens only when its own ticket heads `queue/`. A waiter whose ticket is gone
was never the head, so it polled until `DEVBOX_POOL_DEADLINE` and said nothing. On a live
host, `devbox status` showed an empty queue and a quarter of the tokens free while three gates
waited for an hour.

- **A lost ticket comes back.** Each pass of the acquire loop checks its own ticket under the
  lock. A missing one is written again under its original name, so its `seq`, and with it its
  place in line, is the one it queued with. The waiter prints one line that says so. A missing
  `queue/` or lock file is made again first.
- **A ticket that cannot come back ends the wait.** The pool exits 78 with
  `devbox-pool: lost its queue ticket ...` on stderr. The client exits 11, or 77 under
  `DEVBOX_STRICT=1`.
- **An orphaned waiter stops.** `devbox-pool run` acquires in a subshell. A signal that ends
  the `run` process while it queues leaves that subshell polling, with the ssh session's
  stdout and stderr still open, so the client stayed "queued" until the deadline. Each pass now
  checks that the `run` process still carries the start time it queued with, and an orphan
  removes its ticket and exits.
- **The reaper removes only a dead waiter's ticket.** A ticket's second line records its
  waiter's start time, and `_reap` removes the ticket when that pid is gone or carries another
  start time. A ticket with no start time line falls back to `kill -0`.
- **`server/install.sh` keeps live state.** It runs `mkdir -p` on each state directory and sets
  the owner and mode of the directories alone. It removes, moves and rewrites no file under
  `/run/devbox-pool`, and `tests/test-pool-lost-ticket.sh` runs its provisioning line against
  live tickets to hold that.

### 3.4 A job that dies and a job that hangs

A grant is keyed by PID and reaped when that PID is gone, so a killed job leaks nothing. That
covers a job that DIES and none of a job that HANGS. A gate blocked on a socket read is alive,
`kill -0` says so on every pass, and its tokens never come back. On a shared host, one hung gate
starves every other project.

So `meta/<pid>` records the two things liveness cannot see. The process start time, from field
22 of `/proc/<pid>/stat`, defeats PID reuse: a recycled PID has a different start time. The
grant time gives an age. A grant with no meta file has an UNKNOWN age, never 0, and an unknown
age is never reclaimed.

`devbox-pool status` marks a grant past `DEVBOX_MAX_GRANT_SECONDS` (3600). It acts on nothing.
`devbox-runner reconcile` decides, and the watchdog runs it (`docs/targets.md` section 8).
**Report before reclaiming** is the rule: taking a grant back from a gate that is merely slow
causes the over-subscription the pool exists to prevent. So reconcile run by hand reports and
changes nothing, `--reclaim-idle` takes back only a grant that is past its cap and idle or
orphaned, and `--reclaim-db` is a separate flag, because ending a backend ends somebody's
running gate.

### 3.6 The weight by age

Under `pressure`, two runs admitted a settle time apart can both burst once their preparation
ends. Pausing one is no answer: a frozen gate keeps its rows and advisory locks in the shared
Postgres, so other gates block behind it, its broker heartbeats and test timeouts fire while it
is frozen, and a frozen cgroup frees no memory.

So at every grant and every release, a reap included, under the pool lock, the pool writes
`cpu.weight` of each running workspace by grant order: the oldest gets 1000, each newer one half
the one before it, and none below 100. A released workspace goes back to 100. CPU weight acts
only when cores are short, so on a calm host it changes nothing, and under contention the
oldest run keeps its pace and finishes first.

- **Grant order** is the granted epoch of `meta/<pid>`, then the pid for two grants in one
  second. A grant whose container is not named yet still takes its place.
- **The container comes from the meta file's `container-id` line**, which the run writes once
  its container exists, under `pressure` whatever `DEVBOX_CPU_LIMIT` says. A held run writes
  the weights again on each poll until `go`, so a container that `ensure-workspace` creates
  after the grant gets its place and not the weight `ensure-workspace` wrote.
- **`DEVBOX_CPU_LIMIT` keeps its meaning.** 1 writes the hint as `cpu.max` and the idle limit at
  the release; 0 writes `max` and leaves it. The memory rules of section 2 stay as they are.
- **A weight that cannot be written is left.** The next grant or release writes every weight
  again. The write prints nothing, because it runs inside other callers' output.

### 3.7 A drained host

An operator once had to restart shared hosts. No setting stopped new gates, so the operator
waited for an idle moment and raced the next grant. `devbox-runner drain on` writes `/etc/devbox/drain`, one line
`<epoch> [<reason>]`, and while that file exists:

- the head of the queue is never granted, under either rule, rule 1 on an empty host included.
  The pool reads the file under its lock on every pass of the queue loop, so the drain lands
  at the next pass;
- every running grant goes on, untouched;
- every ticket keeps its place. A run that waits in several queues is granted elsewhere; a run
  that waits only here is granted at the undrain, within its own ceiling and
  `DEVBOX_POOL_DEADLINE`. A queued run prints one line that names the drain;
- `queue-estimate` answers `unknown` (section 4.1), `snapshot` puts no start on a ticket, and
  `status` and `admission` name the drain instead of a rule's verdict.

The file is in `/etc`, so a reboot keeps it. `lib/devbox-lib.sh` reads it for the pool and the
runner alike (`devbox_drain_read`), and a file that does not parse still drains: the operator
wrote it to take the host out. `docs/operating.md` "Draining a host" and `infra/README.md` hold the
commands and the restart sequence.

## 4. The queue estimate

`devbox-pool queue-estimate <want> <min>` answers how long a gate with that ask would wait now.
The `probe` verb carries its answer (`docs/targets.md` section 3).

```
wait 2400 11 32/32 3/3 2
admission tokens 3 - - - - - - - -
```

| Field | Values |
|---|---|
| verdict | `now`, `wait`, `unknown`, `never` |
| seconds | an integer, or `-` when the verdict carries no number |
| samples | the SMALLEST sample count of any slug the estimate rested on |
| tokens | `<held>/<total>` |
| jobs | `<jobs>/<max jobs>`, with `-` for the max under `pressure` |
| queued | tickets waiting, not counting the caller |

The second line is the admission record, which the `probe` verb sends after the probe line
(`docs/targets.md` section 3). It names the rule and the readings the pool judged by:

```
admission pressure 3 18.40 25 0.00 5 1.20 10 12 fits
```

| Field | Values |
|---|---|
| rule | `pressure` or `tokens` |
| jobs | the running jobs |
| cpu idle, and its limit | the idle share as `avg10` prints a figure, then `DEVBOX_ADMIT_CPU_IDLE`. `-` while no job runs, because rule 1 reads no idle share |
| memory some, and its limit | `/proc/pressure/memory` `some` avg10, then `DEVBOX_ADMIT_MEMORY_PRESSURE` |
| io full, and its limit | `/proc/pressure/io` `full` avg10, then `DEVBOX_ADMIT_IO_PRESSURE` |
| settle left | the seconds until the newest grant is `DEVBOX_ADMIT_SETTLE` old |
| headroom | `fits` or `short`, the memory rule of section 2 |

Under `tokens` every field after the jobs is `-`. `devbox_admission_line` and
`devbox_admission_parse` in `lib/devbox-lib.sh` own the format.

It is a verb of its own, not more fields on `status`. Several programs read the first line of
`status` as a protocol, and new fields there would break all of them to save one verb.

Samples is the smallest count, not a sum, because an estimate is only as good as its weakest
input. An answer that rests on eleven samples of one slug and one sample of another is a
one-sample answer.

### 4.1 How the number is computed

The pool records how long each grant lasted. `cmd_release` appends `now - granted_at` to
`history/<slug>` under the same lock that removes the grant, and keeps the newest 20 lines.
`_reap` records nothing: a crashed or killed gate's runtime is not a sample of how long a gate
takes. Neither does a held grant that ended in an abort or the prep limit, because its gate
never ran. A sample runs from the grant to the release, the preparation included, because that
is how long the tokens were taken.

The slug is lane 1's slug, whichever lane ran (section 5.2). One history slug is one machine,
one project and one worktree, which is one gate run again and again, and the estimate of a
worktree then rests on all its runs rather than on a few per lane.

Under the lock, after `_reap`, the estimate runs a discrete simulation of the rule the real
acquire applies. `_simulate_queue` holds it, and the `status` view's snapshot calls the same
function, so the two can never disagree.

1. A min above the total is `never`. Such a gate can never be granted, and without this verdict
   it would wait out the full deadline before anybody learned why.
2. Each running job ends at its grant time plus the median of its slug's history. A running
   job or a queued ticket whose slug has no history makes the verdict `unknown`.
3. The caller's ticket goes on the tail of the queue, arriving now.
4. The simulation grants the head by the rule of section 3.2, advances time to the next job
   that ends, frees its tokens, and repeats. The answer is the time at which the caller's
   ticket is granted.
5. The loop runs at most 100 times. A modelling error must not spin.

A drained host (section 3.7) answers `unknown`, with no number, after the `never` check of
step 1 and before the simulation's answer. Nothing can project when the operator lifts the
drain, so `wait` would carry an invented number, and `never` would make a client exit 8 and
name `DEVBOX_MIN_TOKENS` as the fix. A client skips the host on its degraded health line
before it reads the verdict.

### 4.1.1 Under pressure

The verdict keeps its format. `now` is the real rule's answer, never the model's: an empty
queue whose head rule 1 or rule 2 of section 3.2 would grant this pass. It comes before
`unknown`, because a host whose running jobs have no history yet can still admit.
`_simulate_queue` keeps its model, with the core count as the total, each ticket at the hint it
would get, the settle time between two grants and the job limit, as the real rule applies it.
`never` is only a min above the core count.

**The hold.** With a job running, a host whose real rule refuses the head now on the job limit,
the memory rule, the idle share or a pressure limit grants nothing in the model until a running
job ends. How long a reading stays over its limit cannot be projected, so the hold lifts at the
first projected release, where the token model frees tokens. The number errs short, the
direction section 4.2 chooses. A job past its median ends at `now` in the model, and that end
lifts nothing, because its load is what refuses. A host whose every running job is past its
median answers `unknown`, and its detail line names the refusal. MEASURED on 2026-11-17: the
status view showed "starts now" for a run that had already queued for over eight minutes, on a
host with none of its cores free. The model knew the job limit and none of the readings, so the
estimate of such a host was one pass, `DEVBOX_POOL_POLL`, and a client read it as inside the
affinity grace (section 5.3) while another host stood idle.

The busy wait counts in both. The caller's ask arrives now, so `now` needs its wait to be 0: the
whole want free. A host that would hold the run for its wait answers `wait` with at least the
wait left, so the client never reads such a host as the one that grants first. The model grants
each ticket no earlier than its arrival plus its wait, with the free cores of the idle share the
estimate read. `snapshot` reads the idle share too, outside the pool lock, while a ticket waits,
so `devbox status` costs 1 s more on a host with a job running and a queue. With no reading the
model counts the cores it has not hinted out instead.

### 4.2 What the estimate refuses to do

**Any unknown duration makes the whole verdict `unknown`.** No partial guess, no zero standing
in for a missing sample, no median borrowed from another slug.

**The history does not survive a reboot.** `/run` is a tmpfs, so after a reboot every slug has
no samples, and the verdict is `unknown` until a few gates finish. That is correct, not a bug.

**The estimate is biased short, on purpose.** The median of an even sample is the LOWER middle,
and a duration is not scaled by the token count it was measured at, so a gate that will run on
fewer tokens is modelled as faster than it will be. Both choices send more runs to a remote
host and fewer to a laptop. That is the safe direction, because the laptop is the one that can
run a weaker gate.

**A ticket ahead may leave before its turn.** A run waits in the queue of every eligible target
(section 5), so a ticket that is about to be granted on another host still counts as work ahead
in each simulation it is in. That part of the estimate is an upper bound, and it errs toward
waiting.

## 5. Where the wait sits in a gate

`devbox verify` runs these steps in order:

| Step | Where | What it does |
|---|---|---|
| probe and select | every listed target, in parallel | the handshake, the health line and the queue estimate of every target, then `check-requires`. `devbox_select` keeps the eligible targets (`docs/targets.md` sections 3 and 4) |
| join | each eligible target, in parallel, after the affinity grace (section 5.3) | `lock` takes a free lane of this worktree (section 5.2), then `run` in hold mode takes a place in that target's queue (section 5.1) |
| first grant | the laptop | the first `devbox-pool: held <granted> <want>` line wins. Every other join gets `abort`, and its lane lock closes |
| `ensure-workspace` | the granted target | creates the lane's container at the grant's CPU limit, its Postgres role and database, and answers the DSN. The client records the affinity |
| `sync`, `sync-finish` | the granted target | the tree reaches the workspace |
| `setup` | the granted target | `DEVBOX_SETUP`, such as `npm ci` or `uv sync`: minutes on a cold workspace |
| `go` | the granted target | the client sends `go`, then the env header and the gate's stdin, on the held `run` session |
| gate | the granted target | the gate runs in the pool process that holds the grant |

**The handshake runs first.** A host on another protocol is refused before the client pays
for anything. An image that cannot serve the project is a durable failure whose fix is in the
deployment, so `check-requires` also runs before any queue decision: it reports exit 6 whatever
the queue is doing, and a passing queue never masks it.

**The grant comes before the preparation.** Before protocol 3 the token wait ran last, so no
tokens were held through `npm ci`. The cost was that the client chose one target from the
probe, paid for the workspace, the lock, the sync and the setup there, and only then queued.
The choice was final. MEASURED: tickets waited up to tens of minutes in the queue of a full
target, while a second target ran at about a third of its CPU and a third was nearly empty. In
repeated samples over half an hour, one target was full in every one while another averaged a
quarter of its tokens. The probe is an estimate, minutes old by the time a gate is ready, and a
ceiling can end a wait but never move it.

So a run now waits in the queue of every eligible target and takes the first grant, and only
then pays for the preparation on that one target. The tokens are held through the sync and the
setup: seconds on a warm lane, which syncs the changed files and skips most of the setup, and
minutes once per worktree, lane and target on a cold one. The preparation runs under the grant's
CPU limit, so it is limited and counted as the gate is.

**Nothing central.** No broker, no master host and no shared queue. Each target's pool stays
the one authority for its own tokens, memory and jobs, and each client schedules its own runs
over the targets it lists. Each pool stays FIFO: a run is in several queues, and it leaves all
of them at its first grant.

### 5.1 The hold mode of `run`

gate-root runs `devbox-pool run --hold`. The pool queues and grants exactly as section 3 says.
At the grant it sets the CPU limit (section 1.1), writes `devbox-pool: held <granted> <want>` on
stderr, and waits for one line on stdin:

| Line | What the pool does |
|---|---|
| `go` | records `go <epoch>` in the meta file, reads the env header that follows (a count, then that many `NAME=value` lines, at most 256), writes it to a 0600 file under `/run`, and runs the gate with `--env-file` naming that file, as `run` always did |
| `abort`, or the end of stdin | releases the grant at once, writes the idle CPU limit back, records no duration, and exits 0 |
| no line within `DEVBOX_HOLD_PREP_SECONDS` | releases the grant, writes the idle CPU limit back, prints `devbox-pool: released the grant: no go within <N>s`, and exits 80 |
| any other line | releases the grant, says what it refused, and exits 2 |

The client ends a join that lost by writing `abort`, closing its stdin and dropping its ssh
session. A pool that is still in its queue sees both. It tests its stdin on every pass of its
queue: at the end of stdin it removes its ticket, prints `devbox-pool: the client of this queued
run is gone, so its ticket goes` and exits 0, while the session process may still live. That
end comes when the client exited, even by SIGKILL with its ssh still running, when it dropped
the join, or when sshd closed the connection; the gate account's sshd block ends a connection
whose client stopped answering in 60 s (`ClientAliveInterval 15`, `ClientAliveCountMax 4`). A
line that arrives while the run queues is kept, and the hold takes it at the grant as the line
it waits for, so an `abort` with stdin still open releases the grant the moment it is taken.
MEASURED before the stdin test: most tickets in one host's queue belonged to clients
that had exited tens of minutes earlier. The pool also watches that session while it queues,
as it does while its gate runs: a session process whose start time changed is gone, and the
pool then removes its ticket within one poll (`DEVBOX_POOL_POLL`, 2 s). Before that watch, the
ticket stayed until its own turn, up to `DEVBOX_POOL_DEADLINE`, and a phantom at the head of the
queue blocked every run behind it. The lane wait of `gate-root` stops on the same test. A held grant on
another target gets the `abort` line at once. Two grants in the same moment therefore cost a few seconds of tokens on
one of them.

**The gate's clock starts at `go`.** `DEVBOX_GATE_MAX_SECONDS` and the watchdog's stall rule
read the meta file's `go` line, and a grant with no `go` line is skipped by both. The
preparation has its own limit, `DEVBOX_HOLD_PREP_SECONDS`, a host key in `/etc/devbox/config`,
default 900, which `server/install.sh` records like the other pool keys. A watchdog that counted
from the grant would charge a cold workspace's setup to the gate. Reconcile's stuck cap of a
grant with its own `max-seconds` grows by the time from the grant to `go`, for the same reason.

The client maps the pool's 80 to its own exit 12 only beside the line above, so a gate's own 80
keeps its code. Under `DEVBOX_STRICT=1` 12 is 78, with `::devbox-infra::prep-limit` on stderr.
The gate did not run, so neither code is a test result. A cold lane is the usual cause, and the
next run there is warm.

The defaults of `DEVBOX_HOLD_PREP_SECONDS` and `DEVBOX_AFFINITY_GRACE` (section 5.3) are not
yet measured against the warm and the cold preparation of a real gate. The late-binding queue
spec, R20, owns that measurement.

### 5.2 Lanes

One worktree once had one workspace per target, and its lock admitted one run. MEASURED:
several runs of one worktree started at once. One held the lock, and the others waited on that
host's `flock` for tens of minutes while the host ran at about a third of its CPU.

So a worktree has up to `DEVBOX_LANES` workspaces per target. A lane is a full workspace, with
its own container, both volumes, Postgres role and lock. `DEVBOX_LANES` is a key of the
project's `.devbox/config.env`: default 2, at most 4, and a value outside 1 to 4 is refused with
exit 2. The project sets it, because each lane costs the project's own disk and memory on every
target it runs on.

- **Lane 1 keeps the slug of protocol 2.** Every warm workspace stayed warm across the upgrade.
- **Lane 2 and up hash the lane.** `devbox_slug` takes the lane as an input of the hash, so the
  last seven characters, which `devbox_pg_ident` keeps for the Postgres role, stay a full hash
  for every lane. A suffix such as `-l2` on lane 1's slug would push hash characters out of
  those seven, and two worktrees could then share one role.
- **`lock <wait> <lane slugs>`** tries each lane's `/run/devbox-locks/<slug>.lock` with
  `flock -n`, lane 1 first, and answers `LOCKED <slug>` for the first that is free. When every
  lane is busy it tries again every second until the wait has passed. So a worktree uses lane 2
  only while lane 1 is busy, and lane 1 is the warm one. The lock is held by a session that
  reads stdin, so a dropped laptop releases it.
- **The wait is `DEVBOX_LOCK_WAIT`**, 3600 s by default, read from the laptop's environment. A
  run that got no lane on any eligible target within it exits 4. A run whose lanes on one target
  are all busy still waits in the queue of every other target.
- **One history per worktree.** The pool records the durations of every lane under lane 1's
  slug (section 4.1). Affinity names a target, not a lane.
- **`ensure-workspace` creates under `<slug>.create`.** The run holds `<slug>.lock` from the
  `lock` verb on, so a blocking lock on that file in `ensure-workspace` would wait on its own run.
  `gc`, `gc-volumes` and `gc-rescue` skip a workspace whose `.lock` or `.create` is held.
- **gc keeps every lane** from 1 to `DEVBOX_LANES` of a live worktree, so a lane above a lowered
  count is collected with its container, both volumes and its role. `gc-rescue` evicts the least
  recently used lane first.

### 5.3 The affinity grace

A worktree that ran on a target last has a warm workspace there. On another target its first
run uploads the whole checkout and runs the full setup (`docs/targets.md` section 5). So when
the affinity target is eligible and its estimate is `now`, or a number of seconds at most
`DEVBOX_AFFINITY_GRACE`, the client joins the affinity target alone first. It joins the other
targets when the grace has passed with no grant, or when the affinity join ended. When the
affinity target is not eligible, has no record, or estimates more than the grace or `unknown`,
the client joins every eligible target at once.

`DEVBOX_AFFINITY_GRACE` is a key of `.devbox.env`, default 60 seconds, and 0 turns the grace off.
It is the developer's preference, like `DEVBOX_MAX_QUEUE_WAIT`. `--target <name>` joins that one
target, with no grace.

### 5.4 The ceiling

`DEVBOX_MAX_QUEUE_WAIT` in `.devbox.env` is the developer's ceiling. Unset or 0 is no ceiling.
It does two things, and never decides which targets are joined:

- each join sends it to its pool as `--max-wait`;
- it counts from the first join, the grace included. When it runs out with no grant, the client
  aborts every join and applies rules 4 to 6 of `docs/targets.md` section 4: a rental, the local
  fallback of section 6, or exit 8.

Rented targets keep rule 4, and a rental is never joined beside the deployed targets. A
Hetzner server that rule 4 rents runs the server half, and the run then joins it alone.

## 6. The queue-full fallback

`DEVBOX_QUEUE_FULL_ACTION` decides what happens when no target is eligible, or when the
ceiling runs out with no grant.

- **`fail`**, the default, exits 8, and the gate runs nowhere.
- **`local`** runs the project's gate on the laptop, after two checks.

**A fallback must never run a gate that is quietly weaker than the remote one.** A project
declares in `DEVBOX_REQUIRES` the system tools its gate needs, and a laptop may carry none of
them. A gate run here without them skips or errors the tests that need them, and can still
exit 0. So before any fallback:

1. `devbox requires-local` checks each `DEVBOX_REQUIRES` token on this machine, in the three
   token forms of `docs/workspace-image.md` section 6. Given no tokens at all, it exits 2: a
   check of nothing that reports a pass is the same silent green.
2. A project that names `postgres` in `DEVBOX_SERVICES` is refused, because only a target
   provisions the role, the database and the URL behind that service. A gate run here would find the URL
   unset, skip every test that needs it, and exit 0.

When every check passes, the client prints a banner that names this machine and the queue
state that caused the fallback, runs the local gate, and returns its code. When any check
fails, the client prints what this machine lacks, does NOT fall back, and keeps waiting: it
joins the targets it waited on again, with no ceiling, so
`DEVBOX_POOL_DEADLINE` bounds that wait. The developer's ceiling is a preference about their time. A
weaker gate is the failure this tool exists to prevent, and when the two conflict, the second
wins.

**The local paths a person chooses stay unchecked.** `devbox verify --local`, a missing
`.devbox.env`, and a file that lists no target all run the local gate with no requirement
check. Each is a choice a person made. The queue fallback is the only local path that a busy
host chooses on the developer's behalf, so it is the one that must refuse. A check on
`--local` would also remove the escape hatch for a developer on a broken network.

`requires-local` is the third copy of the token dispatch, beside `devbox-image-check` and
`devbox-runner check-requires`. Two of them run their probes inside a container over ssh, and
this one runs in the current shell. The version rule they share lives in the library, in
`devbox_version_match_text`.

## 7. Exit codes

| Code | From | Meaning |
|---|---|---|
| 4 | client | no lane of this worktree was free on any eligible target within `DEVBOX_LOCK_WAIT` (section 5.2) |
| 7 | client | the workspace's memory cap killed the gate: the cgroup's `oom_kill` count grew while the gate ran |
| 8 | client | no target can take the gate within the ceiling, the ceiling ran out with no grant, or a `never` verdict on every target. The gate did not run, here or there |
| 12 | client | the pool released the grant because the gate did not start within `DEVBOX_HOLD_PREP_SECONDS`. 78 under `DEVBOX_STRICT=1`, with `::devbox-infra::prep-limit` |
| 75 | pool | the pool gave up waiting for tokens and ran nothing |
| 80 | pool | a held grant got no `go` within `DEVBOX_HOLD_PREP_SECONDS`. The client reads it as 12 only beside the pool's line |

8 covers two messages with different fixes. A ceiling that ran out names
`DEVBOX_MAX_QUEUE_WAIT` in `.devbox.env`. A `never` verdict names `DEVBOX_MIN_TOKENS` in the
project's config beside `DEVBOX_TOTAL_TOKENS` in the host's config.

7 reads `devbox-runner oom-count <slug>` before the gate and after a non-zero status, and fires
only when the count grew. The kernel kills a worker mid-run, the test framework dies before it
writes its summary, and the gate's own exit code carries no cause. The counter was readable in
one file per container the whole time. A counter the client cannot read leaves the gate's own
status alone and says so: an unreadable counter must never turn a failing test into a
reported kill.
