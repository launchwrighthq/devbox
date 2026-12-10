# devbox status: one view of every target, every gate and every rental

Date: 2026-11-12
Status: implemented. Phases 1 to 5 of section 13 are on main, released, and proven against the
deployed targets and a live RunPod pod (the note below). The operator approved it on 2026-11-12,
with the four choices of section 16 (A1 to A4).
Status note: proven from a consumer checkout with the client of main. `devbox doctor` passed
every check on each deployed target, all on protocol 8 with that client's library. One `devbox status` printed every live gate on each host
with its tokens, run time, time left, CPU, memory and watchdog limit, a queued ticket with its
place, and the runs of this laptop joined to them. `devbox status --watch` ran 40 frames on a
pseudo-terminal, entered and left the alternate screen and the hidden cursor once each, marked
a late block `(as of ...)`, and exited 0. `DEVBOX_PROTOCOL_VERSION` went from 6 to 7 for this
spec (section 6). A later library change made it 8, so R32 holds at 8. The Hetzner record keeps
its hourly price in EUR since the Hetzner create step records it. RunPod, proven from a consumer checkout with
client 1.0.0: `devbox runpod up` rented one 16 vCPU pod. `devbox status` showed it under its
worktree name with its hourly price, an `up` time read from RunPod's own creation time, an
`about ... so far` cost, the idle line read from the pod over ssh, and the sum row.
`devbox runpod down` deleted it, the record turned `terminated: true`, and the next
`devbox status` printed `runpod    no rental`. On 2026-11-12 the view became one line per target
with bars and one table of every gate (section 16, A5 to A8, R33 to R37), and ran against the
live targets.
Subject: show a developer, in the terminal, what each deployed target is doing, where their
own gates are, how long each one has run and has left, what it uses, where they stand in the
queue, and what each rental costs.

This builds on three documents: `docs/targets.md` (the targets, the probe, selection, the
watchdog and its health line), `docs/architecture.md` (the gate account, its verbs and the
client transport) and `docs/rented-targets.md` (the rented targets).

## 1. The gap

A developer who waits on a gate today has three sources, and none of them answers "where is my
gate".

| Source | What it shows | What it does not show |
|---|---|---|
| `==> waiting for N tokens (min M)` and `==> granted N tokens after Ns` from `devbox verify` | this one run, on this one target | the queue ahead, how long the gate has left, any other run |
| `devbox doctor`, through the `pool-status` verb | `held/total jobs/max`, then one `pid <pid> tokens <n> age <s>` line per grant | which grant is mine, the queue, CPU and memory per gate, time left |
| `devbox runpod status` | `pod.json` of the current worktree, printed raw by `jq .` | the price so far, the idle countdown, a pod of another worktree, a pod no record knows |

`devbox doctor` is a prerequisite check. It takes seconds per target and prints a block of
checks a developer does not need while a gate runs. Nothing prints the per-ticket queue at all:
`devbox-pool queue-estimate` simulates every ticket ahead and then reports only the caller's.

A pod that no record knows costs money until somebody looks at the RunPod console. RunPod bills
per hour while the pod exists, and only the pod's own idle watcher deletes it
(`docs/rented-targets.md` section 2, `devbox-rented-idle`).

## 2. Terms

The terms of `docs/targets.md` section 1 keep their meaning. New terms:

| Term | Meaning |
|---|---|
| status | the command `devbox status`, and the gate verb `status` it sends |
| snapshot | the reply of one target to the `status` verb: one host record, one record per run, one per ticket |
| run | one `devbox-pool run` that holds a grant: a gate that runs now |
| ticket | one `devbox-pool` queue entry: a gate that waits for tokens |
| mine | a run or ticket whose workspace container carries this laptop's machine id in its `devbox.machine` label |
| rental | one RunPod pod or Hetzner server that a devbox client created |
| watch mode | `devbox status --watch`: the view redraws until the developer quits |

"Mine" means this laptop, not this person. Two developers who share a laptop share "mine". A
developer with two laptops sees the other laptop's gates as `other`. The machine id is the only
owner identity the host has (`devbox-runner` writes the label at `ensure-workspace`).

## 3. The command

```
devbox status [--watch] [--interval <seconds>] [--target <name>]
```

- With no option, the command reads every target once, prints one view and exits. This is the
  form for a script, an agent and a non-terminal output.
- `--watch` redraws the view every `--interval` seconds (default 3, at least 2) until the
  developer presses `q` or Ctrl-C. It needs a terminal on stdout. Without one it exits 2 with
  "--watch needs a terminal".
- `--target <name>` reads one deployed target, `runpod` or `hetzner`. Without it, the command
  reads every target in `DEVBOX_TARGETS` and every provider of section 9.
- `--interval` without `--watch` exits 2.

The command runs inside a checkout. It reads `.devbox.env` with the loader `devbox verify`
uses (`docs/targets.md` section 2), so a linked worktree borrows the main checkout's file, and
`DEVBOX_STRICT=1` lets the environment win as it does for verify. A checkout with no
`.devbox.env`, or one that sets neither `DEVBOX_TARGETS` nor `DEVBOX_RENT` and no provider key,
exits 2 with "no target to show: set DEVBOX_TARGETS or DEVBOX_RENT in .devbox.env".

Status is read-only. It takes no lock, creates no workspace, writes no affinity record, starts
no rental and deletes none. It writes one thing: the unreachable cache (`docs/targets.md`
section 6), because a target that did not answer in 3 seconds is a true fact the next verify
can use. It never reads that cache, so a target that is back shows as back.

## 4. The view

One line per deployed target, in `DEVBOX_TARGETS` order, then one table of every gate, then
one block per provider. The mockup below is the watch-mode view on a terminal 100 columns wide.
The one-shot view is the same text without the header line and its blank line.

```
devbox status  14:02:11  every 3s  q quits                                              ⠹

lan1      ok        tokens ████████ 30/32    cpu ███░░░░░ 12.0/32  mem █████░░░ 40G/64G    jobs 2/3
cloud1    ok        tokens ░░░░░░░░ 0/16     cpu █░░░░░░░ 0.3/16   mem █░░░░░░░ 4.0G/32G   jobs 0/3
lan2      unreachable (no answer in 3s)

  STATE      TASK             TARGET  TOKENS   TIME  LEFT        CORES  MEM
▶ running    app/feat-login   lan1        20  6m12s  ~3m          12.3  7.1G/16G
  running    other laptop     lan1        10  1m03s  ~11m          9.1  4.0G/16G
▶ queued #1  app/fix-cache    lan1     10-20    50s  starts ~3m
  setup      tools/bump-deps  cloud1          1m10s
  lost       app/old-fix      lan1            1h05m  lan1 has no such gate

runpod    feat-login     pod a1b2c3  16 vCPU  $0.50/h  up 1h12m  about $0.60 so far
                         idle 4m, deletes itself in 1h56m
          not recorded   pod x9y8z7  devbox-cpu-...  $0.50/h  up 3d2h  about $37.00 so far
          2 pods  $1.00/h  about $37.60 so far

hetzner   no rental
```

The view replaced a first form on 2026-11-12 (section 16, A5). That form printed one block per
target with one line per gate, and a block of this laptop's runs above the targets. On live
hosts, one gate showed in two places under two names, several repositories each showed a
worktree under the same name, and a load average far above the core count printed in the same
colour as an idle host.

### 4.1 The target line

| Field | Source on the host |
|---|---|
| health (`ok`, `degraded`, `down`, `stale`, `unknown`), and the reason at the end of the line | `/run/devbox/health`, read as the probe reads it (`docs/targets.md` section 3). `stale` is a health line older than 90 seconds, the age at which verify skips the target |
| `tokens ████████ 30/32` | `pool_held` over `/run/devbox-pool/grants`, and the pool's `TOTAL`. Yellow when every token is held |
| `cpu ███░░░░░ 12.0/32` | the cores busy over a 1-second sample of the aggregate `cpu` line of `/proc/stat` (user, nice, system, irq and softirq, of every field but guest and guest_nice), and `nproc`. One decimal. Yellow from 70% of the core count, red from 90%. Through 3.0.0 this was `load`, the 1-minute field of `/proc/loadavg` (section 4.1 note) |
| `mem █████░░░ 40G/64G` | `MemTotal` less `MemAvailable`, of `MemTotal`, from `/proc/meminfo`. Yellow from 75%, red from 90% |
| `jobs 2/3` | the grant count and `DEVBOX_MAX_JOBS`. Yellow when the count is at the limit |

A bar has 8 cells, and the filled count is rounded. Any use above 0 fills one cell at least, so a
host that does a little never reads as one that does nothing. The cells are `█` and `░` when the
locale's charmap is UTF-8, else `#` and `.`.

`tokens` is a RESERVATION and `cpu` is a measurement. The two stand side by side for the reason
`docs/pool.md` section 1.1 gives: two gates have reserved every token of a host while its load
average sat near a quarter of its core count.

The measurement was the load average until a grant became a cgroup `cpu.max` limit in 3.0.0.
The kernel counts every runnable task in the load average, and a task that its CPU limit
throttles stays runnable. A host whose gates used nearly all of its cores then showed a load of
several times its core count in red, and another showed red with much of its CPU idle.
The host record keeps the word in its place and shape (section 6), so the protocol did not
change. A host not yet redeployed still sends its load average in that word.

The health word has a column of its own, so the bars of every target line start in the same
column. A target that is not `ok` reads as skipped before any number.

### 4.2 The table

The table has one row per gate that runs, per gate that waits, and per run of this laptop that
no target holds (section 10). The rows sort in four groups: running, queued, on this laptop,
lost. Within a group, the targets keep their order, then a running gate sorts by its grant
time, a queued gate by its place in line, and a run of this laptop by its start.

| Column | A running gate | A queued gate | A run of this laptop |
|---|---|---|---|
| mark | `▶` (`>` outside UTF-8) for a gate of this repository | the same | the same |
| `STATE` | `running`, or `stopping` when the watchdog stopped it and the grant is not yet returned | `queued #1`, the place in FIFO order from 1 | its phase: `probe`, `rent`, `sync`, `setup`, `queued`, `running`, or `lost` |
| `TASK` | see below | see below | see below |
| `TARGET` | the target | the target | the run file's target |
| `TOKENS` | the grant, from `grants/<pid>` | `min-want`, from the ticket file | empty |
| `TIME` | host clock now, minus the grant time in `meta/<pid>` | host clock now, minus the ticket's creation | laptop clock now, minus the phase start |
| `LEFT` | `~3m`, the median of this slug's recorded runs (`history/<slug>`) minus the time run; `2m over` past it; `-` with no history | `starts ~3m` from the pool's simulation (section 5.2), `starts now`, or `start unknown` | empty |
| `CORES` | cores in use over a 1-second sample: `usage_usec` of `cpu.stat` read twice | empty | empty |
| `MEM` | `memory.current`, then `/` and `memory.max` when there is a cap | empty | empty |
| note | the stop reason; `the watchdog stops it in 4m` in the last 10 minutes of `max-seconds` for this laptop's own gate; `1 OOM kill` from `memory.events` | none | `<target> has no such gate` when lost; `no answer from <target>` when the target did not answer |

The `TASK` of a gate of this laptop is `<repository>/<worktree>`, or the repository alone for its
main checkout. The client takes it from the worktree path in this laptop's run file of that slug,
or, for the repository status runs in, from `git worktree list` and the slug each worktree
gives. A slug that neither source names shows as the slug. A gate of another laptop shows as
`other laptop`, with no name (section 5.2). A name past 36 characters is cut, with `…`.

A gate of the repository status runs in is marked: its row starts with `▶` and its name is bold.
A gate of another laptop is dim. The repository is the git common dir of the checkout status
runs in, so every worktree of it counts.

A row with nothing past `TIME` starts its note in the `LEFT` column. Past four empty columns, the
note of a lost run began near column 100, and a watch on a narrower terminal cut it off.

Every duration of a gate uses the HOST clock for both ends: the host sends its own epoch with the
snapshot, and the client subtracts on that. A laptop clock that is 40 seconds off then changes
nothing.

`~3m` is a projection, exactly as the queue estimate is one. The `~` is part of the field and
never goes away. A median is the only duration the pool records, and a gate that is slower today
is past its median, which the view then says.

The CPU and memory figures describe the workspace CONTAINER, which holds the gate and every
service the gate started inside it. They do not describe the gate process alone.

A queued gate of another laptop shows its place, ask and estimate, so a developer sees what
stands ahead of their own gate.

### 4.3 Lines that replace a target line

| Line | When | Exit code contribution |
|---|---|---|
| `<target>  unreachable (no answer in 3s)` | the master did not open in time (`docs/targets.md` section 3) | 3 |
| `<target>  no answer to status in 25s` | the master opened and the verb did not finish | 3 |
| `<target>  the gate password was refused` | ssh authentication failed | 3 |
| `<target>  host key changed` | the recorded key does not match (`docs/architecture.md` section 6.3) | 3 |
| `<target>  protocol 6, this client speaks 7: deploy is due` | handshake mismatch, or a host that refuses the verb | 5 |
| `<target>  incomplete answer` | the snapshot has no `end` record (section 6) | 3 |

The view never drops a target. A target the command could not read prints its one line with
the reason, in its place in the list, and the table holds none of its gates. When no gate runs
or waits and one target answered at least, the table is the line `no gate runs or waits`.

### 4.4 Spinner, colour and width

- In watch mode, a spinner turns in the header while the next refresh is out. The frames are
  `⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏` when the locale's charmap is UTF-8 (`locale charmap`), else `|/-\`. The
  one-shot view prints no spinner. No row carries a spinner: one beside each row of this
  laptop made every row move on every frame.
- Colour only on a terminal, and never when `NO_COLOR` is set or `TERM=dumb`. Green for `ok`
  and `running`, yellow for `degraded`, `stale`, `queued` and a run past its median, red for
  `down`, `unreachable`, `stopping`, `lost`, an OOM kill and a run within 5 minutes of its
  watchdog limit. Colour adds to the text and never replaces it: every state is also a word,
  so the view reads the same in a log.
- A line that does not fit the terminal width is cut at the width, never wrapped, so a redraw
  never moves the lines under it. The one-shot view does not cut.
- When one target's answer is older than two intervals, because its refresh has not come back,
  its target line ends with `(as of 14:01:56)`. Old numbers are never shown as current.

## 5. The host side

### 5.1 `devbox-pool snapshot`

A new pool verb. Under the pool lock, after `_reap`, it prints:

```
pool <held> <total> <jobs> <max-jobs> <queued> <min-wait>
grant <pid> <starttime> <tokens> <granted-epoch> <slug> <max-seconds> <median> <samples>
ticket <position> <pid> <queued-epoch> <want> <min> <slug> <start-seconds>
```

- Every field the pool cannot read is `-`. A grant with no usable `meta/<pid>` keeps its line
  with `-` in each meta field, for the reason `_status_grants` gives: an unknown age is never
  shown as 0.
- `<median>` and `<samples>` come from `_median` and `_history_count` on `history/<slug>`.
- `<start-seconds>` is the grant time of that ticket in the queue simulation, measured from
  now, or `-` when the simulation answers `unknown` for it.

`<start-seconds>` needs the simulation `cmd_queue_estimate` runs, for every ticket in place of
the caller's ticket at the tail. The simulation moves into one function,
`_simulate_queue`, which both verbs call. `queue-estimate` keeps its first line exactly: it is
a protocol that `devbox-verify` reads through the probe, and `tests/test-devbox-pool.sh` pins it.
A second copy of the simulation would drift from the first, which is the failure
`devbox_handshake_verdict` records for the version parse.

The snapshot holds the lock only while it reads files and simulates, the same work
`queue-estimate` does today. It runs no docker call and no sleep under the lock, because every
`acquire` on the host polls the same lock.

### 5.2 `devbox-runner status <machine-id>`

A new runner verb. It calls `devbox-pool snapshot`, then adds what the pool does not know,
OUTSIDE the pool lock:

1. The health line, read as `devbox_probe_line` reads it.
2. For each grant and each ticket, the owner. `docker inspect` of `ws-<slug>` gives the
   `devbox.machine` label. A match with the argument is `me`, anything else is `other`. One
   `docker inspect` call names every container at once.
3. For each grant whose workspace container exists, the cgroup figures. The runner reads
   `usage_usec` from `cpu.stat` for every such container, sleeps 1 second ONCE, and reads it
   again. It reads `memory.current`, `memory.max` and the `oom_kill` count from
   `memory.events`. The cgroup path is the one reconcile reads today
   (`/sys/fs/cgroup/system.slice/docker-<id>.scope`), through the same function, so the two
   readers cannot disagree on where a container's cgroup is.
4. For each grant, the watchdog's stop reason, when `/run/devbox-pool/stopped/<pid>.<starttime>`
   exists.
5. For `other`, the slug is replaced with `-` before the reply leaves the host.

Every docker call runs under `timeout -k 5 10`. A call that fails leaves `-` in its fields and
the rest of the reply stands.

Hiding the slug of `other` is not a security boundary. Whoever holds the gate password can name
any slug in a gate verb (`docs/architecture.md` section 5.1 accepts that). The rule keeps the
view about the developer who reads it, and keeps a hostname and a branch name of another laptop off every
screen that runs status.

### 5.3 The gate verb `status`

| Verb | Words | What gate-root runs | Replaces |
|---|---|---|---|
| `status` | machine id | `devbox-runner status <machine-id>` | nothing |

`devbox-gate` and `gate-root` both check the machine id with the guard the `gc` verb applies to
its own machine id. gate-root bounds the runner call with `timeout 20`. A new verb goes into
BOTH programs and gets its rejected-shape cases in the gate dispatch test, per AGENTS.md
("The gate account").

`pool-status` stays as it is, for `devbox doctor`.

## 6. The reply format and the protocol

The reply of the `status` verb:

```
<protocol> <lib-sha256> <host-epoch>
host <health> <health-age> <held> <total> <jobs> <max-jobs> <queued> <load1> <cores> <mem-avail> <mem-total> [<health reason>...]
run <run-id> <owner> <slug> <tokens> <granted-epoch> <max-seconds> <median> <samples> <cpu-pct> <mem-bytes> <mem-max-bytes> <oom-kills> <state> [<stop reason>...]
ticket <position> <owner> <slug> <want> <min> <queued-epoch> <start-seconds>
end
```

- The first line carries the handshake, as the probe line does. The client applies
  `devbox_handshake_verdict` to it before it reads any other line.
- `<run-id>` is `<pid>.<starttime>`, the pool's `DEVBOX_RUN_ID`.
- `<owner>` is `me` or `other`. `<state>` is `running` or `stopping`.
- A free-text field (the health reason, the stop reason) is the rest of its line, as in the
  probe, because it holds spaces.
- `end` is the last line. A reply without it was cut, by a timeout or a dropped connection, and
  the client shows `incomplete answer` in place of a view built from part of the data.

`devbox_status_line` (the host) and `devbox_status_parse` (the laptop) go into
`lib/devbox-lib.sh` and own the format, as `devbox_probe_line` and `devbox_probe_parse` own the
probe line. The library changes, so `DEVBOX_PROTOCOL_VERSION` goes from 6 to 7.

That bump has a cost a developer sees. `devbox verify` refuses a target whose protocol is not
its own, so a client on protocol 7 cannot run a gate on a host that still runs protocol 6.
Every target is deployed (`./deploy --all` in the deployment directory) before any consumer
moves its pin to the release. The release notes and the README say so in that order. A host on protocol 6 refuses `status` as an unknown verb,
and the client reads that empty answer as a handshake failure, as it does for the probe
(`docs/targets.md` section 3).

## 7. The client side

### 7.1 `client/libexec/devbox-status`

A new program, dispatched by `client/bin/devbox` through `runnable`, like every other
subcommand. It sources `devbox-config`, `devbox-transport` and `devbox-targets`, and reuses:

- the `.devbox.env` loader and its strict-mode rule (`docs/targets.md` sections 2 and 9),
- the master open with its 3-second connect and 10-second limit, and the unreachable result
  (`docs/targets.md` section 3),
- `devbox_gate status <machine-id>` with a 25-second limit, the limit the probe has,
- `devbox_machine_id` for the argument, and `devbox_slug` to map a slug back to a worktree of
  this repository.

It sends the verb to every target in parallel, one background job per target, each writing its
reply to a file in the private dir. It waits for every job, then renders. A target that fails
fills its place with the line of section 4.3.

### 7.2 Watch mode

- One `ControlMaster` per target for the whole session, opened at the first refresh, closed with
  `ssh -O exit` from the EXIT trap. The gate password authenticates once per target per
  session, not once per refresh.
- A refresh starts one background job per target. The render loop runs every 0.25 seconds: it
  reads each target's newest complete reply, turns the header spinner, and reads one key with
  `read -rsn1 -t 0.25`. `q` leaves. Ctrl-C leaves too, with exit 0, because it is the normal way
  out of a watch.
- A target whose job of the last refresh is still out gets no second job. A slow target never
  stacks calls on itself.
- An unreachable target is tried again every 30 seconds, not every refresh, so a watch off the
  LAN does not spend 3 seconds of every refresh on a LAN-only target.
- The screen: the alternate screen buffer and a hidden cursor on start (`tput smcup`,
  `tput civis`), the cursor home and clear to end of screen on each redraw, and both restored by
  the EXIT trap (`tput cnorm`, `tput rmcup`). A trap that does not restore leaves the
  developer's terminal without a cursor.

### 7.3 What a refresh costs a host

One `status` verb per target per refresh: one sudo, one `devbox-pool snapshot` under the lock,
one `docker inspect`, two cgroup reads per run, and a 1-second sleep outside the lock. At the
default 3 seconds, ten developers in watch mode are about three calls a second on one host. The
2-second floor of `--interval` exists so that a typo of `--interval 0` cannot turn every laptop
into a busy loop against the pool lock.

## 8. Exit codes

| Code | When |
|---|---|
| 0 | every target and every provider answered. In watch mode, the developer quit |
| 1 | a provider API call failed (section 9) |
| 2 | a usage or configuration error: an unknown option, `--watch` without a terminal, no target to show |
| 3 | at least one target did not answer, refused the password, changed its host key, or sent an incomplete answer |
| 5 | at least one target needs a deploy (section 6) |

With several failures, the code is the first non-zero one in target order, then providers, as
`devbox gc` does (`docs/targets.md` section 7). Every failure is a line in the view, so the
code never is the only record of it. Status runs no gate, so the strict exit map
(`docs/targets.md` section 9) does not apply to it.

## 9. Rentals

A provider block appears when `DEVBOX_RENT` names the provider, or when `.devbox.env` sets its
key (`RUNPOD_KEY`, `HCLOUD_TOKEN`). A provider named in `DEVBOX_RENT` with no key prints
`<provider>  no key in .devbox.env, not checked`. Rentals cost money, so a provider the
configuration knows about is never left out of the view in silence.

### 9.1 RunPod

Two sources, joined on the pod name:

1. The local records. For every worktree of this repository (`git worktree list --porcelain`),
   `<git-dir>/devbox-runpod/pod.json` with `"terminated": false`. Each gives the worktree, the
   pod name and id, `hourly`, `cpus` and `createdAt`.
2. The account. One `GET /pods` with `RUNPOD_KEY`, filtered to names that `runpod_owner_name`
   accepts, so a pod devbox did not create never shows.

| Row | When |
|---|---|
| `<worktree>  pod <id>  ...` | a record and a live pod agree |
| `not recorded  pod <id>  <name>  ...` | a live devbox pod with no record in this repository: another laptop, another repository, or a record that was lost |
| `<worktree>  record says pod <id>, RunPod has no such pod` | a record with `terminated: false` and no live pod |

For each live pod: vCPU, `$<hourly>/h`, `up` (now minus `createdAt`, or the API's creation time
for an unrecorded pod), and `about $<x> so far`, which is hourly times hours up. It is an
estimate, and the word "about" stays: RunPod's invoice is the record of what was billed.

For a recorded pod, the idle countdown comes from the pod itself: one
`bash /opt/devbox/runpod-runtime status` over the record's own ssh config, under `timeout 10`.
`idleSince` and `idleSeconds` give `idle 4m, deletes itself in 1h56m`. `devbox-rented-idle`
moves `idleSince` forward while a gate runs, so an idle time under one minute cannot tell a
busy pod from one that just went idle. The row then says `busy, or idle under 1m`. A pod that does not answer prints
`idle state unknown (no answer in 10s)`. An unrecorded pod has no key on this laptop, so it has
no countdown.

The last row sums the live pods: count, total `$/h`, and total so far.

Status never deletes a pod. `devbox runpod status` deletes the record of a pod RunPod no longer
has, through `runpod_down`. The new command only reports that state and names
`devbox runpod down` as the repair. A read-only command that sometimes deletes would make every
watch refresh a possible delete.

In watch mode, the API call and the ssh call run at most every 30 seconds per provider, whatever
the interval. The price does not change during a rental, and the API has a rate limit.

### 9.2 Hetzner

The rented Hetzner server runs the full server half (`docs/rented-targets.md` section 4), so once it is ready it
is a deployed target for status: the client sends it the `status` verb at
`DEVBOX_TARGET_HETZNER`. Its target line follows the deployed targets, and its gates are rows
of the table (section 4).

The billing row follows the RunPod row: from `<git-dir>/devbox-hetzner/server.json`, and from one
`GET /servers` filtered to the devbox label. `devbox hetzner up` records the server type's
gross hourly price for the server's own location, read from the create answer, as `hourly`
(the field RunPod's record uses) with `currency: "EUR"`. The Hetzner block prints its prices
and costs with `EUR`, and the RunPod block with `$`. A record without `hourly` prints
`price not recorded`, never a price the client looked up later at a rate that may have
changed.

## 10. Runs on this laptop

The host sees a gate only from the moment it asks for tokens. Before that, a run probes, syncs
and runs `DEVBOX_SETUP`, which takes minutes on a cold workspace (`docs/targets.md` section 5). A rented
pod has no pool at all.

`devbox verify` and `devbox run` write one file per run, `<private dir>/runs/<pid>`, by rename:

```
<started-epoch> <phase-epoch> <phase> <target> <slug> <worktree path>
```

The phases are `probe`, `rent`, `sync`, `setup`, `queued`, `gate`. The run rewrites the file at
each change of phase and removes it from its EXIT trap. Status removes a file whose pid is gone
or whose start time does not match, the same identity test the pool applies to a grant.

Status prints these runs as rows of the table (section 4.2), with the phase as the state and the
time in that phase:

```
  setup      tools/bump-deps  cloud1          1m10s
  lost       app/old-fix      lan1            1h05m  lan1 has no such gate
```

A run in phase `queued` or `gate` on a deployed target is the same gate as a `me` ticket or run
in that target's answer. The client joins them on target and slug, and the run gets no row of
its own, so one gate never shows two different clocks.

A run in phase `queued` or `gate` for more than 60 seconds, on a target that answered without
its slug, is `lost`. Verify runs once waited over an hour on gate connections whose far end
was gone, and the first form of the view showed them as gates that ran. The 60 seconds cover
the moment between the queued phase and the ticket, and between the grant's return and the end
of the run. A target that did not answer makes no run lost: the run keeps the state of its
phase, and its note says `no answer from <target>`.

The file holds a worktree path, so it lives in the private dir (mode 0700, `docs/architecture.md` section 6.2),
never in `/tmp`.

## 11. Tests

Every case follows the house rule: a stub state directory or a stub reply, one run, an exact
expected output.

| File | What it proves |
|---|---|
| `tests/test-pool-snapshot.sh` | grant and ticket records from a written state dir; `-` for a missing meta file; FIFO position sorted numerically, across a digit-count change in seq; `<start-seconds>` of the LAST ticket equals the `queue-estimate` answer for the same ask on the same state; `queue-estimate`'s first line is byte-identical before and after the move to `_simulate_queue` |
| `tests/test-runner-status.sh` | owner from a stub `docker inspect`; `other` slugs replaced with `-`; CPU percent from a stub cgroup root (`DEVBOX_CGROUP_ROOT`) whose `usage_usec` changes between reads; the stop reason from a `stopped/` file; a docker call that fails leaves `-` and the reply still ends with `end` |
| the gate dispatch test | the `status` verb: one hex machine id accepted; no word, two words, a non-hex word, a word with a space refused with exit 2 in both programs |
| `tests/test-devbox-status.sh` | the one-shot view from stub replies for `lan1` and `cloud1`, with every bar worked by hand: every row of section 4.3; host clock used for every duration; an incomplete reply; exit codes 0, 2, 3, 5 and the first-in-order rule; `NO_COLOR` gives no escape bytes; the block characters with a UTF-8 charmap; a bold name for a gate of this repository and a dim row for another laptop's; a non-terminal with `--watch` exits 2 |
| `tests/test-devbox-status-rentals.sh` | stub RunPod API and stub pod ssh: the three row kinds of 9.1, the sum row, no DELETE ever sent, `about` on every cost |
| `tests/test-devbox-status-local.sh` | run files: a dead pid removed, a recycled pid removed, the join with a host record shows one clock, a run lost after its server answered without it, and no run lost when the server did not answer |

Watch mode is tested through one rendered frame: an environment variable,
`DEVBOX_STATUS_FRAMES=1`, makes the loop draw one frame and exit, so a test can read the
alternate-screen and cursor sequences and check that the EXIT trap restores both.

The client tests use `lan1`, `cloud1` and `.invalid` hosts and join the `TESTS` list of
`tools/export-client.sh`, because they run without the server half. The pool
and runner tests do not join it.

## 12. Files

| Path | Change |
|---|---|
| `client/libexec/devbox-status` | new |
| `client/bin/devbox` | the `status` arm and its usage line |
| `client/libexec/devbox-verify`, `client/libexec/devbox-run` | the run file of section 10 |
| `server/bin/devbox-pool` | `snapshot`, and `_simulate_queue` shared with `queue-estimate` |
| `server/bin/devbox-runner` | `status` |
| `server/bin/devbox-gate` and `gate-root` | the `status` verb |
| `lib/devbox-lib.sh` | `devbox_status_line`, `devbox_status_parse`, `DEVBOX_PROTOCOL_VERSION=7` |
| `README.md` | a `devbox status` section, the exit code table, the deploy-before-pin note of section 6 |
| `AGENTS.md` | a layout row for `devbox-status`, and `status` in the runner and pool rows |
| `docs/architecture.md`, section 5.3 | one row for the `status` verb |

`devbox-status` sits under `client/libexec/*`, so the definition-of-done `shellcheck` glob
covers it on the day it lands.

## 13. Phases

Each phase ends with the AGENTS.md definition of done.

1. **Host.** `_simulate_queue`, `devbox-pool snapshot`, `devbox-runner status`, the gate verb,
   the library format and protocol 7. Done when the pool, runner and dispatch tests of section
   11 pass and `queue-estimate`'s first line is unchanged.
2. **One-shot view.** `devbox-status` for deployed targets, section 4 without the spinner. Done
   when `tests/test-devbox-status.sh` passes and one real run against a deployed target prints a
   gate that is running there.
3. **Watch mode.** Section 7.2 and the spinner. Done when the frame test passes and a 10-minute
   watch on a real gate leaves the terminal with its cursor after `q` and after Ctrl-C.
4. **Rentals.** Section 9.1, and section 9.2 with `price not recorded` until `server.json`
   holds `hourly`.
5. **Runs on this laptop.** Section 10.

Only phase 1 changes the library. Phases 2 to 5 change the client half alone, so none of them
moves the protocol again. All five phases ship in one release.

## 14. Not in scope

- A `--json` output. The one-shot text keeps one record per line and a word for every state, so
  a script can read it. A JSON form waits until a caller needs one.
- Cancelling a gate from the view. Stopping a run is the watchdog's job (`devbox-pool stop`),
  and a key in a status view that stops a gate is one keystroke from a lost hour of work.
- History: past gates, their durations, failure counts. `history/<slug>` holds the durations and
  nothing else.
- The owner as a person. The host knows a machine id and nothing more (section 2).

## 15. Risks

- **The protocol bump blocks verify against an old host.** Section 6. The order is: deploy
  every target, then move the pin.
- **A 1-second CPU sample is noisy.** A gate between two test files reads near 0% for that
  second. The watchdog judges a stall over `DEVBOX_GATE_STALL_SECONDS` (1200), so a developer
  who reads 0% once is reading one second, and the view says `cpu` with no claim beyond that.
- **Ten watchers on one host.** Section 7.3. The lock is held only for file reads, and the
  interval has a floor.
- **The estimate is wrong for a slow gate.** Section 4.2 shows "past its usual" in place of a
  number below zero, and the watchdog limit line gives the hard bound.

## 16. Decisions after approval

The operator answered four questions on 2026-11-12.

| ID | Decision |
|---|---|
| A1 | The default is one printout. A live view needs `--watch` (section 3) |
| A2 | A run or ticket of another laptop shows as `other`, with no slug (section 5.2) |
| A3 | The runs on this laptop (section 10) are in scope, as phase 5 |
| A4 | The cost of a rental is hourly price times uptime, labelled `about`. No billing API is read (section 9) |

After the first form ran against live hosts, the operator found it unreadable and answered four
more questions on 2026-11-12.

| ID | Decision |
|---|---|
| A5 | One line per target with a bar for tokens, load and memory, then one table of every gate, in place of one block per target (section 4) |
| A6 | The marked gates are those of the repository status runs in, every worktree of it included (section 4.2) |
| A7 | A run that waits on a connection whose far end is gone shows as `lost` (section 10), and the gate ssh gets a keepalive that ends such a connection in one minute, in a commit of its own |
| A8 | The view is built first, and this spec follows it in the same branch |

## 17. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| R1 | `devbox-pool snapshot` prints one `pool` record, one `grant` record per grant and one `ticket` record per ticket, with `-` for every field it cannot read | `tests/test-pool-snapshot.sh` against a written state dir | built |
| R2 | The start estimate of the last ticket in a snapshot equals the `queue-estimate` answer for the same ask on the same state | `tests/test-pool-snapshot.sh` compares the two on one state dir | built |
| R3 | The first line of `devbox-pool queue-estimate` is byte-identical before and after the simulation becomes one shared function | the existing `tests/test-devbox-pool.sh` cases pass unchanged | built |
| R4 | The snapshot holds the pool lock for file reads and the simulation only, with no docker call and no sleep under it | a test gives a stub `docker` and `sleep` that fail while the lock is held | built |
| R5 | `devbox-runner status <machine-id>` marks each run and ticket `me` or `other` from the `devbox.machine` label, and sends `-` as the slug of every `other` | `tests/test-runner-status.sh` with a stub `docker inspect` | built |
| R6 | The runner reports CPU percent of one core over one 1-second sample, memory now, the memory cap and the OOM kill count from the container's cgroup | `tests/test-runner-status.sh` with a stub cgroup root | built |
| R7 | A run the watchdog stopped shows state `stopping` with its reason | `tests/test-runner-status.sh` with a `stopped/<run-id>` file | built |
| R8 | Every reply ends with an `end` record, also when a docker call fails | `tests/test-runner-status.sh` | built |
| R9 | The gate verb `status` accepts exactly one hex machine id in `devbox-gate` and in `gate-root`, and refuses every other shape with exit 2 | the gate dispatch test | built |
| R10 | `devbox_status_line` and `devbox_status_parse` live in `lib/devbox-lib.sh`, and `DEVBOX_PROTOCOL_VERSION` is 7 | `tests/test-protocol-handshake.sh` and `tests/test-handshake-fingerprint.sh` pass with 7 | built |
| R11 | `devbox status` prints one line per target in `DEVBOX_TARGETS` order, then the table of section 4.2 | `tests/test-devbox-status.sh` against stub replies for `lan1` and `cloud1` | built |
| R12 | Every duration in the view uses the host clock for both ends | `tests/test-devbox-status.sh` with a laptop clock that is off | built |
| R13 | A target the command could not read keeps its place in the view, with the reason line of section 4.3 | `tests/test-devbox-status.sh`, one case per row of section 4.3 | built |
| R14 | The exit code is 0, 1, 2, 3 or 5 as section 8 says, the first non-zero code in target order | `tests/test-devbox-status.sh` | built |
| R15 | `NO_COLOR`, `TERM=dumb` and a non-terminal output give no escape bytes | `tests/test-devbox-status.sh` | built |
| R16 | `--watch` without a terminal, `--interval` without `--watch`, and `--interval` below 2 each exit 2 | `tests/test-devbox-status.sh` | built |
| R17 | Watch mode draws on the alternate screen with a hidden cursor and restores both on `q`, on Ctrl-C and on any exit | the one-frame test with `DEVBOX_STATUS_FRAMES=1` | built |
| R18 | Watch mode authenticates once per target per session, never stacks a second call on a slow target, and tries an unreachable target at most every 30 seconds | `tests/test-devbox-status.sh` counts stub ssh calls over several frames | built |
| R19 | The RunPod block shows each recorded pod, each live devbox pod that no record knows, each record whose pod is gone, and a sum row, and never sends a DELETE | `tests/test-devbox-status-rentals.sh` with a stub API | built |
| R20 | Every rental cost in the view carries the word `about` | `tests/test-devbox-status-rentals.sh` | built |
| R21 | A provider named in `DEVBOX_RENT` with no key prints a line that says so | `tests/test-devbox-status-rentals.sh` | built |
| R22 | The rented Hetzner server has a target line and its gates are in the table, its block has a billing row, and the row prints `price not recorded` when `server.json` has no `hourly` | `tests/test-devbox-status-rentals.sh` | built |
| R23 | `devbox verify` and `devbox run` keep one run file per run in the private dir, rewritten at each phase and removed on exit | `tests/test-devbox-status-local.sh` | built |
| R24 | Status removes a run file whose pid is gone or recycled, and shows a joined run with one clock | `tests/test-devbox-status-local.sh` | built |
| R25 | Status writes the unreachable cache and never reads it, takes no lock and changes nothing on a target | a test runs status against stub targets and checks that only the cache file changed | built |
| R26 | `devbox status` is in the `devbox` usage text and dispatches through `runnable` | `tests/test-cli-dispatch.sh` | built |
| R27 | The new client tests join the `TESTS` list of `tools/export-client.sh`, and the pool and runner tests do not | `bash tools/export-client.sh` into a temp dir exits 0 | built |
| R28 | `README.md` has a `devbox status` section, the exit code rows and the deploy-before-pin order, and `packaging/client/README.md` has the command | read both files | built |
| R29 | `AGENTS.md` has a layout row for `client/libexec/devbox-status`, and the runner, pool and gate rows name the new verbs | read the file | built |
| R30 | `docs/architecture.md` section 5.3 has a row for the `status` verb | read the file | built |
| R31 | `bash tests/run-tests.sh` is green and the AGENTS.md `shellcheck -x` command prints nothing and exits 0 | run both from the worktree root | built |
| R32 | Every deployed target runs protocol 7 before any consumer moves its pin | `devbox doctor` from one consumer after the deploy | deployed |
| R33 | Each target line has a bar of 8 cells for tokens, busy cores against the core count and memory in use, in the colours of section 4.1, ASCII outside a UTF-8 charmap | `tests/test-devbox-status.sh`, the main case, the block character case and the cpu bar case | built |
| R34 | A gate of this laptop is named `<repository>/<worktree>`, and a gate of the repository status runs in has the mark and a bold name | `tests/test-devbox-status.sh` and `tests/test-devbox-status-local.sh` | built |
| R35 | A run in phase `queued` or `gate` for over 60 seconds, on a target that answered without it, shows as `lost`, and a target that did not answer makes no run lost | `tests/test-devbox-status-local.sh` | built |
| R36 | The gate ssh sets `ServerAliveInterval=15` and `ServerAliveCountMax=4`, also on the run verb's own connection | `tests/test-target-select.sh` | built |
| R37 | No row of the table carries a spinner, and a target line older than two intervals ends with `(as of HH:MM:SS)` | the watch cases of `tests/test-devbox-status.sh` | built |
