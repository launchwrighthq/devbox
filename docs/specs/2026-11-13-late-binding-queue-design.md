# Late-binding queue: a run waits on every target and takes the first grant

Date: 2026-11-13
Status: design. The operator approved it on 2026-11-13 with the choices recorded in the note
below. Nothing is built.
Status note: the operator chose an affinity grace (section 3.2), asked for CPU limits
(section 6) and lanes (section 5) in this spec rather than in later ones, and left the strict
mode code of exit 12 and the start of the gate's clock to the author. Section 2 records both:
78 (D11), and the clock starts at `go` (D10). After that approval, on 2026-11-13, the operator
added memory admission to this spec and chose a fixed headroom, swap and a soft limit per
workspace over any estimate of a gate's size (A1 to A3, section 7).
Subject: replace "choose a target, then wait in its queue" with "wait in the queue of every
eligible target, run on the first that grants", give each worktree more than one workspace
per target, make a token a real CPU limit, and admit by free memory with swap and a soft limit
as the safety net, with no central queue and no master host.

Today the client chooses one target from a probe (`docs/targets.md` section 4), then pays for
the workspace, the worktree lock, the sync and the setup there, and only then joins that
target's pool queue (`docs/pool.md` section 5). The choice is final. A run that queued on a
full target stays in that queue when another target it lists frees up. This spec moves the
choice to the moment a pool grants tokens. It continues `docs/pool.md` and `docs/targets.md`,
and it changes both.

## 1. What went wrong

MEASURED on the deployed targets that the same clients listed.

### 1.1 Tickets stayed in a full queue

- Tickets waited up to tens of minutes in the queue of a target whose pool was full, by
  tokens and by jobs. In the same minutes another target admitted more jobs and ran at about
  a third of its CPU. The tickets had queued when the
  probe found no target that fit now. Rule 3 then picked the smallest estimated wait, and
  nothing asked again.
- In repeated samples over half an hour, one target was full in every one, with most of its CPU
  busy, while another averaged a quarter of its tokens and of its CPU.

The probe answer is an estimate, and it is minutes old by the time the gate is ready.
`docs/pool.md` section 5 says so, and `--max-wait` exists for that reason. `--max-wait` only
ends a wait. It cannot move one.

### 1.2 One worktree ran one gate at a time

Several runs of one worktree started at once. One held the worktree lock, and the others waited
on that host's `flock` for tens of minutes, while the host ran at about a third of its CPU. One
worktree has one workspace per target, and its lock admits one run. The other targets could
have taken some of them. `devbox status` showed them as `sync`, because the sync phase of the
run file covers the lock wait too.

### 1.3 A token did not limit CPU

Every workspace container on one host had no CPU quota: its cgroup's `cpu.max` read `max`. A
token count only sets `DEVBOX_TOKENS` and `PYTEST_WORKERS`, and the setup runs outside the
pool. A gate used up to nearly twice its granted tokens in cores. One host with a full pool ran
at a load average of about twice its core count, with high CPU pressure. The queue estimate
rests on durations, and a gate's duration then depends on its neighbours as much as on its
grant.

### 1.4 Memory admission refused work the host could do

The pool admits a job only when `MemAvailable - DEVBOX_MEMORY_RESERVE - young jobs *
DEVBOX_MEMORY_RAMP_ESTIMATE >= DEVBOX_WORKSPACE_MEMORY` (`docs/pool.md` section 2). The right
side is the kill limit of one workspace, so every new job is charged as if it will grow to its
cap. A young job is charged its ramp on top of the memory it already holds, which lowers
`MemAvailable` too, so it is counted twice.

- One host refused a job with three quarters of a job's cap free beyond the reserve and the
  ramp, while its CPU ran at under a third. It admitted two thirds of its job limit, and two
  thirds of its tokens could not be granted.
- Across the workspaces of every host, the median lifetime peak per project was between a
  sixth and three quarters of the cap, page cache included, and the largest anonymous working
  set at one moment was about half the cap. A few percent of the workspaces on one host ever
  reached the cap.
- No host had swap. When RAM runs out, the kernel's only move is to kill a process. The ramp
  rule exists because of that: a host with no swap ran out of RAM, and the kernel killed test
  workers in several workspaces and the shared broker (`docs/pool.md` section 2).

## 2. The decisions

- **D1. A run joins the queue of every eligible target, and the first grant wins.** An eligible
  target is one that passes every check of selection rule 2 except "fits now": it is
  reachable and healthy, it passes the handshake and `DEVBOX_REQUIRES`, and its verdict is not
  `never`. The client takes the first target whose pool grants, and cancels the run's place in
  every other queue at once.
- **D2. The target is fixed at the grant, and the preparation runs under the grant.**
  `ensure-workspace`, the sync and the setup run on the granted target while the run holds its
  tokens. Then the gate starts in the same pool process that holds the grant.
- **D3. A lane lock comes before the queue, per target.** On each target the run first takes a
  free lane of its worktree (D6), then joins that target's queue. A run whose lanes on one
  target are all busy still waits in the queue of every other target.
- **D4. Nothing central.** No broker, no master host and no shared queue. Each target's pool
  stays the one authority for its own tokens, memory and jobs. Each client schedules its own
  runs over the targets it lists. Section 10 gives the reasons.
- **D5. A held grant has a time limit for its preparation.** A host releases a grant whose
  client has not started the gate within `DEVBOX_HOLD_PREP_SECONDS`, so a stuck client cannot
  keep tokens that other runs wait for.
- **D6. A worktree has up to `DEVBOX_LANES` workspaces per target.** Each lane is a full
  workspace with its own container, volumes, Postgres role and lock. Lane 1 is today's
  workspace.
- **D7. A grant is a CPU limit.** From the grant to the release, the workspace container's
  cgroup allows at most the granted tokens in cores. Outside a grant it allows
  `DEVBOX_IDLE_CPUS`.
- **D8. The affinity target gets a head start.** When the target that ran this worktree last
  can take the run soon, the client waits on it alone for `DEVBOX_AFFINITY_GRACE` seconds
  before it joins the others (section 3.2).
- **D9. The protocol moves.** The host gains the hold mode of `run`, the lane lock and the CPU
  limit, and the library computes lane slugs, so `DEVBOX_PROTOCOL_VERSION` goes from 2 to 3 and
  the release major from 2 to 3. Release 2.0.0 made the protocol equal to the release major
  (`tests/test-version-agreement.sh`), after this spec was first written against protocol 8.
  Every deployed target redeploys, and every consumer bumps its pin, in one window (section 12).
- **D10. The gate's clock starts at `go`.** `DEVBOX_GATE_MAX_SECONDS` and the stall rule of the
  watchdog measure the gate only. The preparation has its own limit (D5). The duration the pool
  records for the queue estimate still runs from the grant to the release, because that is how
  long the tokens were taken.
- **D11. New exit 12, strict code 78.** A preparation that ran past its limit exits 12, or 78
  under `DEVBOX_STRICT=1` with `::devbox-infra::prep-limit` on stderr. The gate did not run, so
  the code must never read as a test result.
- **A1 (2026-11-13). Admission asks for a fixed headroom.** A job is admitted when
  `MemAvailable - DEVBOX_MEMORY_RESERVE >= DEVBOX_MEMORY_HEADROOM`. The cap, the ramp and every
  estimate leave the rule. The host reads one number at the moment of the grant, and the
  operator sets two.
- **A2 (2026-11-13). Every host has swap.** `server/install.sh` gives the host
  `DEVBOX_SWAP_SIZE` of swap, so a memory peak is paged to disk and the gate slows down instead
  of losing a process.
- **A3 (2026-11-13). Every workspace has a soft memory limit below its kill limit.** Above
  `memory.high` the kernel throttles that one workspace and pages its memory out, and kills
  nothing. `memory.max`, the cap, stays the last resort against one runaway gate.

## 3. How a run queues

### 3.1 The steps

| Step | Where | What it does |
|---|---|---|
| 1. probe | every listed target, in parallel | unchanged: handshake, health, queue estimate, `check-requires` |
| 2. filter | laptop | keep the eligible targets (D1). None eligible: rules 4 to 6 of `docs/targets.md` section 4, as today |
| 3. join | each eligible target, in parallel, after the grace of section 3.2 | take a free lane (`lock`, section 5.2), then open `run` in hold mode (section 4) |
| 4. first grant | laptop | read the first `held` line, send `abort` to every other target, and close its lane lock |
| 5. prepare | the granted target | `ensure-workspace` for the lane, write the affinity record, `sync`, `sync-finish`, `setup` |
| 6. go | the granted target | send `go`, then the env header and the gate's stdin, on the held `run` session |
| 7. gate | the granted target | the gate runs in the process that holds the grant, as today |

- **Two grants in the same moment.** The client takes the first `held` line it reads and aborts
  the other at once. The other host releases within one poll (`DEVBOX_POOL_POLL`, 2 s), so a
  duplicate grant costs a few seconds of tokens.
- **The ceiling.** `DEVBOX_MAX_QUEUE_WAIT` counts from step 3, the grace included. When it runs
  out with no grant, the client aborts every join and applies rules 4 to 6 (a rental, the local
  fallback, or exit 8), as the ceiling does today.
- **The lane wait.** `DEVBOX_LOCK_WAIT` (3600 s) bounds the lane wait on each target. A run that
  got no lane on any eligible target within it exits 4, as today.
- **`--target <name>`** joins that one target. It is the same path with one candidate and no
  grace.
- **Rented targets keep their place.** RunPod and Hetzner rentals stay at rule 4. This spec
  does not join a rental's queue.

### 3.2 The affinity grace

A worktree that ran on a target last has a warm workspace there: its next run syncs only the
changed files and skips most of the setup. On another target its first run uploads the whole
checkout and runs the full setup (`docs/targets.md` section 5).

So when the affinity target is eligible and its queue estimate is `now`, or a number of
seconds at most `DEVBOX_AFFINITY_GRACE`, the client joins the affinity target first and joins
the others only when the grace has passed with no grant. When the affinity target is not
eligible, has no record, or estimates more than the grace or `unknown`, the client joins every
eligible target at once.

`DEVBOX_AFFINITY_GRACE` is a key of `.devbox.env`, default 60 seconds, 0 turns the grace off.
It is the developer's preference, like `DEVBOX_MAX_QUEUE_WAIT`. R20 measures the warm and the
cold preparation, and the default follows that measurement.

## 4. The host: `run` in hold mode

The `run` verb gains a hold mode. It keeps the rule that one process holds the grant and runs
the gate (`server/libexec/gate-root`, the comment above `run`).

1. `devbox-pool` queues and grants exactly as `docs/pool.md` section 3 says: FIFO, the head
   takes tokens, the memory rule of section 7, the partial grant after `DEVBOX_MIN_WAIT`.
2. On the grant it sets the lane's CPU limit (section 6), writes one line,
   `held <granted> <want>`, to the session, and waits for one line on stdin.
3. `go`: it reads the env header and the gate's stdin, starts the gate's clock (D10), and runs
   the gate as `run` does today.
4. `abort`, or the end of stdin: it releases the grant at once, restores the idle CPU limit,
   records no duration, and exits 0. A run that never started is not a sample of how long a
   gate takes.
5. No `go` within `DEVBOX_HOLD_PREP_SECONDS`: it releases the grant, restores the idle CPU
   limit, prints `devbox-pool: released the grant: no go within <N>s`, and exits 80. 80 is a
   code of the pool's own beside 75, 78 and 79, and the client maps it to 12 only beside that
   line, so a gate's own 80 keeps its code.

`DEVBOX_HOLD_PREP_SECONDS` is a host key in `/etc/devbox/config`, default 900, which
`server/install.sh` records like the other pool keys.

The ticket gains a third line, `run <machine id hash>.<client pid>`, the hash 16 hex
characters of the sha256 of the machine id. `devbox status` uses it to show one run's tickets
on several targets as one run. The pool reads nothing else from it. The `status` verb shows
every ticket of a host to every gate user, so the id never carries the machine id itself.

## 5. Lanes

### 5.1 What a lane is

A lane is one workspace of one worktree on one target. `DEVBOX_LANES` in the project's
`.devbox/config.env` sets how many a worktree may have on each target: default 2, at most 4.
A value outside 1 to 4 is refused with exit 2. The project sets it, because each lane costs
the project's own disk and memory: its `node_modules`, its virtualenv, its build cache and its
database.

- **Lane 1 keeps today's slug.** Every warm workspace stays warm across the upgrade.
- **Lane k, from 2, has its own slug.** `devbox_slug` in the library takes the lane as an input
  of the hash, so the last seven characters, which `devbox_pg_ident` keeps for the Postgres
  role, stay a full hash for every lane. A suffix such as `-l2` appended to today's slug would
  push hash characters out of those seven, and two worktrees could then land on one role
  (`AGENTS.md`, "A Postgres identifier").
- **One history per worktree.** The pool records the durations of every lane under lane 1's
  slug, so the queue estimate of a worktree rests on all its runs.
- **Affinity is per worktree.** The record names a target, not a lane.

### 5.2 Taking a lane

The `lock` verb takes the wait and the slugs of the worktree's lanes, lane 1 first. On the
host it tries each lane's lock without blocking, takes the first that is free, and answers
`LOCKED <slug>`. When every lane is busy, it tries again every second until the wait runs out.
The lock is still a `flock` held by a session that reads stdin, so a dropped laptop releases it
as today.

A lane with no workspace yet is a free lane. Its first run is a cold one, so lane 1 is always
tried first: a worktree uses lane 2 only while lane 1 is busy.

### 5.3 Collecting lanes

`devbox gc` sends a keep-list. The client puts into it the slug of every lane from 1 to
`DEVBOX_LANES` for each worktree that exists, so a lane above a lowered `DEVBOX_LANES` is
collected. `gc`, `gc-volumes` and `gc-rescue` treat a lane as the workspace it is: each removes
the container, both volumes and the Postgres role together. `gc-rescue` evicts the least
recently used lane first, as it evicts the least recently used workspace today.

## 6. CPU limits

### 6.1 The rule

The pool writes the limit straight into the workspace container's cgroup v2 files, as root:

| When | `cpu.max` | `cpu.weight` |
|---|---|---|
| the grant, in hold mode or plain `run` | `<granted × 100000> 100000`, the granted tokens in cores | `100 × granted`, at most 10000 |
| the release, the abort, the prep limit | `<DEVBOX_IDLE_CPUS × 100000> 100000` | 100 |
| a new container | the idle limit, before its first command | 100 |

- **The setup is inside the grant.** D2 runs the sync and the setup under the grant, so they
  run under the same limit and are counted as the gate is.
- **The idle limit holds the work nobody granted.** Work left in an idle workspace, such as a
  broker a test started and never stopped, gets at most `DEVBOX_IDLE_CPUS` cores, default 1, a
  host key in `/etc/devbox/config`. The watchdog's orphan rule still stops it after its limit.
- **A dead holder's limit comes back.** `_reap` restores the idle limit of a grant whose
  process is gone, and the watchdog's reconcile restores it on any workspace that has a raised
  limit and no grant.
- **It only ever applies inside the workspace.** The shared Postgres, the broker and the host's
  own services get no limit from this rule.
- **One way to find a container's cgroup.** `devbox-runner` already finds a container's cgroup
  file with `container_cgroup_file`. The pool needs the same lookup, so it moves into the
  library, where both read it, rather than a second copy.

### 6.2 What it changes

- **A grant becomes what the pool meant.** A gate's duration depends on its grant, not on its
  neighbours, so the history of a slug and the queue estimate built on it become stable.
- **A gate that used more cores than its tokens runs slower.** A project raises
  `DEVBOX_WANT_TOKENS` to the cores its gate uses, and the pool then counts those cores.
- **The total is the operator's.** On a host where `DEVBOX_TOTAL_TOKENS` is above the core
  count, the sum of the limits can pass the core count. The weights then share the CPU in
  proportion to the grants. `docs/pool.md` section 1.1 changes: a token is now a ceiling of
  cores as well as a reservation.
- **The operator can turn it off.** `DEVBOX_CPU_LIMIT=0` in `/etc/devbox/config` leaves every
  limit at `max`, without a release, because a deployment may find a gate that the limit
  makes too slow before its project raises its tokens.

### 6.3 When the limit cannot be set

A host without cgroup v2, or a container whose cgroup directory the pool cannot find or write,
runs the gate without a limit. The run prints one line,
`devbox-pool: no CPU limit for <slug>: <reason>`, and `devbox doctor` reports the CPU limit of
that target as `skipped`, never `ok`. A limit that silently does nothing is the failure this
section exists to remove, so the line is never dropped.

The docker feature runs workspaces under `sysbox-runc` (`AGENTS.md`, "The docker feature runs
under Sysbox"). R26 proves the limit on such a host, because its cgroup path may differ from
`runc`'s.

## 7. Memory

Three layers replace the cap-based rule of `docs/pool.md` section 2. The first decides who
starts. The second and third decide what happens when the gates then use more than the host
has, and both slow a gate down instead of killing a process.

### 7.1 Admission: a fixed headroom (A1)

```
MemAvailable - DEVBOX_MEMORY_RESERVE >= DEVBOX_MEMORY_HEADROOM
```

| Key | Default | Meaning |
|---|---|---|
| `DEVBOX_MEMORY_RESERVE` | `6g` | unchanged: what the OS, docker, the shared Postgres and the broker keep |
| `DEVBOX_MEMORY_HEADROOM` | `12g` | free memory a new job must find beyond the reserve. 12g is a round default, and a deployment sets it to the peak of its own gates |

- **No estimate, no history, no cap in the rule.** The host reads `MemAvailable` at the grant,
  and the two numbers are the operator's. `DEVBOX_MEMORY_RAMP_SECONDS`,
  `DEVBOX_MEMORY_RAMP_ESTIMATE` and the young-job count leave the pool, and `server/install.sh`
  stops recording them.
- **What stays.** `DEVBOX_MAX_JOBS` stays the ceiling, the rule only ever narrows it, a host
  that cannot read `/proc/meminfo` behaves as the count alone made it, and the first job is
  always admitted.
- **Why a headroom is enough now.** The ramp rule guarded against jobs admitted in the same
  minutes that all grew at once on a host with no swap. Section 7.2 gives every host swap, and
  section 7.3 gives every workspace a soft limit, so the same burst now pages and slows instead
  of killing. The comment that records the incident stays in `devbox-pool`, beside the new
  rule, with the guard that replaced the ramp.
- **`devbox-pool status`** prints `MemAvailable`, the reserve, the headroom and whether the
  next job fits, so a reader sees which rule refused.

### 7.2 Swap on every host (A2)

`server/install.sh` gives the host `DEVBOX_SWAP_SIZE` of swap, default `16g`, a host key in
`/etc/devbox/config`.

1. A host whose active swap is already at least that size keeps its own, and install adds
   nothing.
2. Otherwise install creates `/swapfile-devbox` at mode 0600, runs `mkswap` and `swapon`, and
   adds it to `/etc/fstab`, so it survives a reboot.
3. It writes `vm.swappiness=10` to `/etc/sysctl.d/90-devbox-swap.conf` and applies it, so the
   kernel pages only under pressure and keeps a gate's working set in RAM until then.
4. A swap file that would push the root filesystem past `DEVBOX_RESCUE_TRIGGER_PCT` is refused:
   `provision: FAILED: <reason>`, exit 1, naming the key. A host whose disk is that full would
   otherwise start `gc-rescue` evictions because of its own swap.
5. `DEVBOX_SWAP_SIZE=0` adds no swap. It is the operator's choice, and `devbox doctor` reports
   that target's swap as `skipped (DEVBOX_SWAP_SIZE=0)`, never `ok`.
6. A `swapon` that fails ends the install with `provision: FAILED` and the reason. A host
   without the swap it was told to have must not report a green install.

A workspace can already use swap. The runner sets `--memory` and no `--memory-swap`, and docker
then allows a container as much swap as its memory limit. No container option changes.

### 7.3 A soft limit per workspace (A3)

| cgroup file | Value | What the kernel does past it |
|---|---|---|
| `memory.high` | `DEVBOX_WORKSPACE_MEMORY_HIGH`, default 90 % of `DEVBOX_WORKSPACE_MEMORY` | throttles that workspace's allocations and pages its memory out. Nothing is killed |
| `memory.max` | `DEVBOX_WORKSPACE_MEMORY`, unchanged | kills a process in that workspace, as today |

- **Docker has no flag for `memory.high`.** `--memory-reservation` sets `memory.low`, a floor.
  So `ensure-workspace` writes `memory.high` into the container's cgroup after `docker run`,
  through the same cgroup lookup as section 6, and the watchdog's reconcile writes it again on
  any workspace whose value differs, which covers a container docker re-created after a
  reboot.
- **One greedy gate slows itself.** It pays for its own peak in page-outs, and its neighbours
  keep their RAM. The kill at `memory.max` stays, because a gate that grows without end must
  still end.
- **A limit that cannot be set** prints one line, `devbox-runner: no soft memory limit for
  <slug>: <reason>`, and `devbox doctor` reports it as `skipped`, as section 6.3 does for CPU.

### 7.4 What the operator watches

Swap use and memory pressure become the signals. `devbox-pool status` and the `status` verb
print swap in use beside `MemAvailable`. The watchdog's health line reads `degraded` when swap
in use passes `DEVBOX_HEALTH_SWAP_MAX_PCT`, default 50 % of the swap, so clients stop sending
new gates there until it falls. A host that keeps paging is a host whose headroom is too low
for its gates, and the fix is the operator's: a larger headroom, fewer jobs, or more RAM.

## 8. The client

- **The run file.** `lock` becomes a phase of its own, so a lane wait no longer reads as
  `sync`. The phase `queued` names every target the run waits on. `devbox status` shows a run
  that waits on three targets once in the laptop's list, with the targets beside it.
- **The affinity record** is written when `ensure-workspace` on the granted target returns a
  DSN, as today.
- **Messages.** One line per target as it joins, and one line for the grant:
  `==> devbox: granted 12 tokens on vps2 lane 2 after 41s (also queued on lan1, vps1)`.
- **Exit codes.** 12 is new (D11). Every other code keeps its meaning.

## 9. Order and fairness

- **Each pool stays FIFO.** A run is in several queues and leaves all of them at its first
  grant. A run that waited longer is ahead in each queue it is in.
- **Developers who list different targets.** A client that lists some of the targets joins
  only their queues. It competes only where it can run, and no host needs to know who lists what.
  That is a reason for D4: the set of targets belongs to each client, and a central queue would
  have to learn it.
- **A phantom head.** A run at the head of two queues blocks both until one grants. When the
  other grants first, the abort reaches this host within one round trip and one poll. Today the
  same run blocks one queue for its whole wait.
- **The queue estimate becomes an upper bound.** A ticket of a run that is about to be granted
  elsewhere still counts as work ahead in each simulation. The estimate stays biased in the
  safe direction (`docs/pool.md` section 4.2).

## 10. Why no central orchestrator

A central queue, such as RabbitMQ or any broker in front of the targets, was considered and
rejected for this size.

| Question | A central queue | This design |
|---|---|---|
| Where does it run? | a host every client and every target reaches. None exists. A LAN host is unreachable off the LAN, and a public one is another internet service with its own credentials, TLS and updates | nowhere new |
| What when it is down? | no gate runs on any target, healthy or not, unless it is clustered, which takes three nodes | one target down removes that target only |
| Who may use which target? | the broker must hold each developer's target list and the gate password of each target, a second copy of both | each client lists its own targets, as today |
| Who decides admission? | still each host: `MemAvailable`, live grants and cgroups exist only there. The broker's queue is advice that races the host's | each host, as today |
| What does it add? | one global FIFO, and one place to watch | each pool's FIFO, and `devbox status` already joins every target in one view |

The design follows "late binding" in Sparrow (Ousterhout, Wendell, Zaharia and Stoica,
"Sparrow: Distributed, Low Latency Scheduling", SOSP 2013). A scheduler places a reservation
on several workers and gives the task to the first worker that is free. The paper shows that
decentralised late binding comes close to a central scheduler's wait times without a central
point of failure. Here each laptop is a scheduler and each target's pool is a worker queue.

The shared RabbitMQ on each host is the workspaces' broker. The watchdog restarts it after
failed checks (`server/systemd/devbox-broker-check.*`), so it must never carry the queue of
gates.

**When to revisit.** A central queue earns its place with many more targets, so that each
waiting run's sessions add up (section 11), with priorities across projects, or with a global
order that a person must change by hand. None is true with a handful of targets.

## 11. What it costs

- **Sessions.** A waiting run holds two sessions on each eligible target, the lane lock and the
  held `run`, over the one ssh master the probe opened per target. Ten waiting runs on four
  targets hold 80 sessions on 40 connections, inside sshd's default of 10 sessions per
  connection.
- **Tokens during the preparation.** D2 holds the grant through the sync and the setup.
  `docs/pool.md` section 5 kept the token wait last to avoid that cost. A warm lane syncs
  changed files and skips most of the setup in seconds. A cold lane costs minutes once per
  worktree, lane and target. R20 measures both before the defaults of
  `DEVBOX_HOLD_PREP_SECONDS` and `DEVBOX_AFFINITY_GRACE` are final.
- **Disk and memory for lanes.** A worktree can hold up to `DEVBOX_LANES` workspaces on every
  target it ran on. Each keeps a container, two volumes and a Postgres role until gc or
  `gc-rescue` removes it, and an idle lane's container holds its memory until then.
- **Slower gates where tokens were too few.** Section 6.2.
- **Slower gates under memory pressure.** A gate past its soft limit, or on a host that pages,
  runs slower. That is the trade A1 to A3 make: a slow gate that finishes over a killed worker
  that hangs or fails.
- **Disk for swap.** `DEVBOX_SWAP_SIZE` per host, refused where it would trigger `gc-rescue`.

## 12. Version effect and rollout

- `DEVBOX_PROTOCOL_VERSION` goes from 2 to 3, and `VERSION` goes to 3.0.0. The handshake
  refuses another protocol, so a 3.x client exits 5 against a protocol 2 host, and a 2.x client
  exits 5 against a protocol 3 host.
- One window: deploy every target, then bump every consumer's pin. Between the first deploy and
  the last bump, a consumer on 2.x has no gate on the redeployed targets.
- Build order, each step green on the gate of `AGENTS.md` before the next:
  1. the lane slugs and the cgroup lookup in the library, and the `lock` verb with lanes (D6,
     section 5);
  2. the CPU limits in the pool, with `DEVBOX_CPU_LIMIT` and `DEVBOX_IDLE_CPUS` (D7, section 6);
  3. memory: the headroom rule, swap in `server/install.sh`, the soft limit and the swap health
     check (A1 to A3, section 7);
  4. the hold mode of `run` and the prep limit (D2, D5, section 4);
  5. the client: joins, first grant, abort, grace, lanes, run file and messages (D1, D3, D8,
     section 8);
  6. the documents, the release, the deploy and the live proof.

## 13. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| D1 | a run joins the queue of every eligible target, and runs on the first that grants | a test with two fake targets grants the second first, and finds the gate on the second and no ticket left on the first | merged |
| D2 | the workspace, sync and setup run on the granted target, after the grant and before the gate | a test records the order of verbs per target and finds `run` hold, `ensure-workspace`, `sync`, `setup`, `go` on the granted one | merged |
| D3 | a run whose lanes are all busy on one target still waits in the queue of every other target | a test holds every lane on one fake target and finds the run granted on another | merged |
| D4 | no new service, host or broker exists, and each pool stays the only authority for its grants | the diff adds no daemon, unit or host; `devbox-pool` grants exactly as `docs/pool.md` section 3 says | merged |
| D5 | a host releases a held grant with no `go` within `DEVBOX_HOLD_PREP_SECONDS`, prints its line and exits 80 | a test with a 3-second limit finds the grant released, the idle CPU limit back and the line printed | merged |
| D6 | a second run of a worktree on one target runs at once in lane 2 while lane 1 is busy, up to `DEVBOX_LANES` | a test holds lane 1 and finds the second run on lane 2's slug, and a third run waiting when `DEVBOX_LANES=2` | merged |
| D7 | from the grant to the release a workspace's `cpu.max` allows the granted tokens in cores, and `DEVBOX_IDLE_CPUS` outside a grant | a test with a fake cgroup directory reads both values at the grant and after the release | merged |
| D8 | with an eligible affinity target whose estimate is within the grace, the client joins it alone first and the others after `DEVBOX_AFFINITY_GRACE` | a test with a 2-second grace finds one join, then the rest after 2 seconds; with an estimate above the grace, every join at once | merged |
| D9 | the protocol is 3 and the release is 3.0.0, and the README sentence that names the protocol says 3 | `DEVBOX_PROTOCOL_VERSION=3` in the library, `VERSION` reads 3.0.0 | released |
| D10 | the gate's wall clock and stall rule count from `go`, and the recorded duration runs from the grant to the release | a test holds a grant 5 seconds before `go` and finds the gate's limit counted from `go` and a history sample that includes the 5 seconds | merged |
| D11 | a prep limit that ran out exits 12, and 78 with `::devbox-infra::prep-limit` under `DEVBOX_STRICT=1` | a test with a host that answers the prep line finds both codes and the strict line | merged |
| A1 | the pool admits a job when `MemAvailable` minus the reserve is at least `DEVBOX_MEMORY_HEADROOM`, with no cap, ramp or young-job term | a test with a fake meminfo admits at reserve plus headroom and refuses 1 MB below it, with two young jobs running | merged |
| A2 | install gives a host `DEVBOX_SWAP_SIZE` of swap that survives a reboot, keeps a host's own larger swap, and fails on a `swapon` that fails | a test of the install step with fake `swapon`, `mkswap` and `/proc/swaps` finds the file, the fstab line, the sysctl file, and `provision: FAILED` on a failing `swapon` | merged |
| A3 | every workspace's `memory.high` is 90 % of its cap, or `DEVBOX_WORKSPACE_MEMORY_HIGH`, and reconcile restores a value that differs | a test with a fake cgroup directory reads the value after `ensure-workspace` and after reconcile | merged |
| R1 | `abort` or the end of stdin releases a held grant at once, restores the idle CPU limit and records no duration | a test aborts a held run and finds no grant, the idle limit and no history line | merged |
| R2 | `go` then the env header runs the gate in the process that holds the grant | a test finds the gate's pid under the grant's pid and `DEVBOX_TOKENS` set to the grant | merged |
| R3 | two grants in one moment end with one gate and the other grant released within one poll | a test grants both fake targets at once | merged |
| R4 | `DEVBOX_MAX_QUEUE_WAIT` counts from the first join, and at its end every join is aborted and rules 4 to 6 apply | a test with a 3-second ceiling and two full fake targets finds exit 8 and no ticket on either | merged |
| R5 | `--target <name>` joins that one target only, with no grace | a test with two fake targets and `--target` finds one join at once | merged |
| R6 | rented targets keep rule 4 and are never joined | a test with `DEVBOX_RENT` set and free deployed targets finds no rental call | merged |
| R7 | a run that got no lane on any eligible target within `DEVBOX_LOCK_WAIT` exits 4 | a test with every lane held and a 2-second wait finds exit 4 | merged |
| R8 | the run file shows `lock` as its own phase, and `queued` names every target the run waits on | a test reads the run file during a lane wait and during a two-target wait | merged |
| R9 | `devbox status` shows a run queued on several targets once in the laptop's list, with those targets | a test feeds two snapshots with one run id and finds one laptop row | merged |
| R10 | the ticket's third line names the run, and every reader that reads only the first line works unchanged | the pool tests and the status tests pass with the third line present | merged |
| R11 | lane 1 keeps today's slug, and the slug of every other lane ends in seven hash characters that differ between lanes and worktrees | a library test computes slugs for four lanes of two worktrees and compares their last seven characters | merged |
| R12 | the durations of every lane are recorded under lane 1's slug | a test runs a gate on lane 2 and finds the sample in lane 1's history | merged |
| R13 | `DEVBOX_LANES` outside 1 to 4 is refused with exit 2 | a test sets 0 and 5 and finds exit 2 for each | merged |
| R14 | gc keeps every lane from 1 to `DEVBOX_LANES` of a live worktree and removes a lane above it, with its container, both volumes and its role | a test with `DEVBOX_LANES=1` and a lane-2 workspace finds lane 2 in the plan and lane 1 kept | merged |
| R15 | `gc-rescue` evicts the least recently used lane first | a test with three lanes of different ages finds the oldest removed first | merged |
| R16 | a new container starts at the idle CPU limit, and a dead holder's raised limit returns to it | a test creates a workspace, reads the limit, kills a holder, runs reconcile, and reads the idle limit | merged |
| R17 | with `DEVBOX_CPU_LIMIT=0` no limit is written | a test with the key at 0 finds `cpu.max` untouched | merged |
| R18 | a CPU or soft memory limit that cannot be set prints its line and runs the gate, and `devbox doctor` reports that limit as `skipped` | a test with an unwritable fake cgroup finds each line, the gate's own exit code and the doctor rows | merged |
| R19 | `server/install.sh` records `DEVBOX_HOLD_PREP_SECONDS`, `DEVBOX_IDLE_CPUS`, `DEVBOX_CPU_LIMIT`, `DEVBOX_MEMORY_HEADROOM`, `DEVBOX_SWAP_SIZE`, `DEVBOX_WORKSPACE_MEMORY_HIGH` and `DEVBOX_HEALTH_SWAP_MAX_PCT`, and stops recording the two ramp keys | a test provisions a config with every key and finds each value where its reader looks | merged |
| R20 | the warm and the cold preparation time of a real gate are measured and recorded in `docs/pool.md` section 5, with the defaults that follow | the section gives both, dated, and names the default of `DEVBOX_HOLD_PREP_SECONDS` and `DEVBOX_AFFINITY_GRACE` | proven |
| R21 | `docs/pool.md`, `docs/targets.md`, the README exit code and strict tables, and `packaging/client/README.md` describe the new path | each names the hold mode, the first grant, lanes, the CPU limit, the headroom, swap, the soft limit, exit 12 and strict 78 | released |
| R22 | the new tests are part of `bash tests/run-tests.sh`, and `tools/export-client.sh` exports the client's tests as it does today | the gate command of `AGENTS.md` runs them | merged |
| R23 | every deployed target runs protocol 3, and every consumer pins 3.x | `devbox doctor` passes from each consumer on every target | deployed |
| R24 | a run waiting on a full target is granted on another target that frees up | live: fill one target, start a run, free a second, and find the gate on the second in under one minute | proven |
| R25 | the runs of one worktree started at once spread across lanes and targets | live: start six runs from one worktree with every target free and `DEVBOX_LANES=2`, and find six gates running at once in `devbox status` | proven |
| R26 | a gate's container shows its granted tokens in `cpu.max` and its soft limit in `memory.high` on a host that runs the docker feature under `sysbox-runc` | live: read both files of a running gate's container there | proven |
| R27 | the swap file refuses to push the root filesystem past `DEVBOX_RESCUE_TRIGGER_PCT`, and `DEVBOX_SWAP_SIZE=0` adds none and makes doctor report swap as `skipped` | a test with a fake `df` near the trigger finds `provision: FAILED` naming the key, and a test with 0 finds no file and the doctor row | merged |
| R28 | the health line reads `degraded` when swap in use passes `DEVBOX_HEALTH_SWAP_MAX_PCT`, and `devbox-pool status` prints swap in use | a test with a fake `/proc/meminfo` at 60 % swap in use finds `degraded swap` and the status line | merged |
| R29 | `container_cgroup_file` lives in the library once, and the runner and the pool both call it | `grep` finds one definition, in `lib/devbox-lib.sh` | merged |
| R30 | every deployed target has active swap of at least `DEVBOX_SWAP_SIZE` after the deploy | live: `swapon --show` on each target, read over the operator's ssh | deployed |
| R31 | a host admits a job that the cap-based rule would have refused, and runs a full day of gates with no OOM kill in any workspace | live: one day on the busiest target, the kernel log and every workspace's `oom_kill` count read before and after | proven |
