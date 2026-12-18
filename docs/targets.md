# Targets

A target is one place a gate can run. A developer lists several. A run waits in the queue of
every eligible one and runs on the first whose pool grants. This document says which targets
are eligible, how a run waits on them, why it gives the target that ran a worktree last a head
start, and how a deployed target guards itself against hung work.

## 1. Terms

One word per concept, used the same way in code, messages and docs.

| Term | Meaning |
|---|---|
| target | one place a gate can run, with a name such as `lan1` or `vps1` |
| deployed target | a host that runs the devbox server half all the time |
| rented target | a host that `devbox rent up` rents per hour and that deletes itself when idle: a RunPod pod, a Hetzner server or a DigitalOcean droplet (`docs/rented-targets.md`) |
| rented VM | a Hetzner server or a DigitalOcean droplet. It runs the server half, and `devbox rent up` lists it in `.devbox.env` as a target of the project |
| local | the laptop. `devbox verify --local` and `DEVBOX_QUEUE_FULL_ACTION=local` use this word |
| gate password | the one secret a client uses to run gates on every deployed target |
| gate account | the account `devbox-gate` on a deployed target (`docs/architecture.md` section 5) |
| eligible | a deployed target that passes every check of selection except "fits now" (section 4) |
| join | a run's place on one eligible target: a free lane, then a ticket in its pool's queue (section 4.1) |
| lane | one workspace of one worktree on one target. A worktree has up to `DEVBOX_LANES` per target (`docs/pool.md` section 5.2) |
| affinity | the target that ran this worktree last, which a run joins alone first for `DEVBOX_AFFINITY_GRACE` (section 5) |
| watchdog | the long-running service on each deployed target that finds and stops hung work (section 8) |

The word "local" never names a rented target.

## 2. Listing targets

The developer lists targets in `.devbox.env`, which is gitignored:

```sh
# Targets
DEVBOX_TARGETS=lan1,vps1
DEVBOX_TARGET_LAN1=192.0.2.10
DEVBOX_TARGET_LAN1_HOSTKEY=SHA256:<the line the operator's deploy prints>
DEVBOX_TARGET_VPS1=203.0.113.10:2222
DEVBOX_TARGET_VPS1_HOSTKEY=SHA256:<the line the operator's deploy prints>
DEVBOX_GATE_PASSWORD=

# Rented
RUNPOD_KEY=

# Queue
DEVBOX_MAX_QUEUE_WAIT=600
DEVBOX_QUEUE_FULL_ACTION=fail
DEVBOX_AFFINITY_GRACE=60
DEVBOX_REJOIN_SECONDS=30
```

- `DEVBOX_TARGETS` is an ordered list of names, `[a-z0-9]+`. A name holds no underscore, so
  `DEVBOX_TARGET_<NAME>_HOSTKEY` never reads as the address of a target named
  `<NAME>_HOSTKEY`. `runpod`, `hetzner`, `digitalocean` and `local` are refused as target
  names: `runpod` and `local` are words of `--target`, and the other two named rentals before.
- `DEVBOX_TARGET_<NAME>` is `address` or `address:port`. The user is always `devbox-gate`.
- `DEVBOX_TARGET_<NAME>_HOSTKEY` is the pin of `docs/architecture.md` section 6.3. A missing or
  malformed pin is refused with exit 2.
- `DEVBOX_TARGET_<NAME>_PASSWORD` is the gate password of that target alone. `devbox rent up`
  writes it for each rented VM (`docs/rented-targets.md` section 2.3). `DEVBOX_GATE_PASSWORD`
  is required only when a listed target has no password of its own.
- A rented VM is a target of this list like any other: `devbox rent up` adds `hz1` or `do1`, and
  `devbox rent down` removes it.
- `DEVBOX_RENT` is a removed key. A file that sets it is refused with exit 2 and the repair:
  remove the key, and run `devbox rent up <provider>`, which writes the rented targets into the
  file. A gate never rents.
- A file with no `DEVBOX_TARGETS` runs the gate locally, as a missing file does.

Any number of targets may be on a LAN, and any number may be public. The client does not know
which is which. A target the laptop cannot reach in 3 seconds is unreachable for this run.

A linked worktree borrows the main checkout's `.devbox.env`.

## 3. One call per target to decide

Before it syncs anything, the client sends every deployed target one `probe <want> <min>`, in
parallel, with a 3-second connect timeout. The answer is one line:

```
<protocol> <lib-sha256> <health> <health-age-seconds> <queue-verdict> <queue-seconds> <tokens> <jobs> <queued> [<health reason>...]
```

It holds the handshake (`docs/architecture.md` section 4), the watchdog's health line
(section 8.3) and the pool's queue estimate (`docs/pool.md` section 4). One call answers three
questions, and the master connection it opens serves the lane lock on that target and, on the
granted target, the rest of the run. The held `run` takes a connection of its own.

- The health reason, such as `disk 96%`, is the rest of the line, because it holds spaces. An
  `ok` line has none.
- A field the host could not read is `-`. A missing health file is `missing`, and one that
  does not parse is `invalid`, each with age `-1`. The client skips both.
- `devbox_probe_line` on the host and `devbox_probe_parse` on the laptop own the format, in
  the shared library.
- A pool of 4.1.3 or earlier that admits on pressure applies no job limit, and its jobs field
  is `-` (`docs/pool.md` section 3.2). A later pool writes `<jobs>/<limit>` under both rules.
- After the probe line, a host sends the pool's admission record as a second line
  (`docs/pool.md` section 4): the rule, the running jobs, the idle CPU share and the two
  pressure readings beside their limits, the settle time left and the memory headroom. Every
  3.x client cuts the answer at its first newline, so an older client reads the probe line it
  always read, and the protocol stays. A host older than the record sends none, and the client
  prints the token line.
- When the project sets `DEVBOX_REQUIRES`, each target that answered a probe line also gets
  one `check-requires`.

**Every call of the probe has a time limit.** `ConnectTimeout` covers only the TCP connect and
the banner. A host that accepts the connection and then stalls would hold the whole parallel
probe. So the master open runs under `timeout 10`, and `probe` and `check-requires` each run
under `timeout 25`, which covers gate-root's two 10-second calls on the host. A target that
runs out of time, or whose connection drops mid-call (ssh's exit 255), is unreachable for this
run, and the message names the verb and the limit.

The client therefore needs `timeout`, and it checks for it before the first ssh. A laptop
without GNU `timeout`, such as stock macOS, would see every master open exit 127, mark every
target unreachable, and rent a server on every run of a client that still rented from the
gate.

## 4. Selection

A deployed target is ELIGIBLE when it is reachable, healthy, passes the handshake and
`DEVBOX_REQUIRES`, and its queue verdict is not `never`. It need not fit now. A busy target is
joined, never skipped, because the queue it is in may free first. That holds for a wait over
`DEVBOX_MAX_QUEUE_WAIT` too: the estimate is an upper bound (`docs/pool.md` section 4.2), and
a selection that skipped such a target waited on a shorter estimate alone, or exited 8 at once
when every target was over the ceiling. The ceiling ends the wait instead (section 4.1).

MEASURED before protocol 3, when the client chose one target and the choice was final: tickets
waited up to tens of minutes in the queue of a full target, while a second target ran at about
a third of its CPU and a third was nearly empty. They had queued where the probe pointed, and
nothing asked again.

A target fits now when its host's verdict is `now`. The client does no token arithmetic of its
own. Under `DEVBOX_ADMISSION=pressure` that verdict is the pool's real rule, run on the host
at the moment of the probe (`docs/pool.md` section 4.1.1): an empty host, or a healthy host
whose newest grant is settled. It rests on a 1-second idle sample, and the queued run is judged
again on every pass of its wait, so a host can say `now` and then hold the run for a pass or
more when its cores fill in between.

The client takes the first rule that matches:

1. The affinity target, when it is eligible and fits now, or estimates at most
   `DEVBOX_AFFINITY_GRACE` seconds of queuing. The run joins it alone first, then every other
   eligible target after the grace (section 5).
2. The first target in `DEVBOX_TARGETS` order that fits now. The run joins every eligible
   target at once.
3. Any other eligible target. The run joins every eligible target at once.
4. A ready pod of this checkout, which `devbox rent up runpod` made. The run uses it at once.
   A gate never rents: with no ready pod, this rule does not match.
5. The laptop, when `DEVBOX_QUEUE_FULL_ACTION=local`, under the checks of `docs/pool.md`
   section 6. `devbox run` never takes this rule.
6. Otherwise, when a target was skipped as `unhealthy`, wait for one to clear (section 4.3).
   Else, or when none clears within the wait, exit 8, "no target can take this gate", with one
   line per target saying why.

Rules 1 to 3 all join every eligible target, and they differ only in the grace: rule 1 alone
gives the affinity target a head start, and only when there is another target to join after
it. Rules 4 to 6 apply when no target is eligible, and when the ceiling runs out with no grant
(section 4.1).

An example, with `DEVBOX_TARGETS=lan1,vps1`, `DEVBOX_AFFINITY_GRACE=60`, and a worktree that
last ran on `vps1`:

- On the LAN, both are free. Rule 1: the run joins `vps1` alone, is granted at once, and runs
  warm there.
- On the LAN, `vps1` estimates 40 seconds and `lan1` is free. Rule 1: the run joins `vps1`
  alone. When `vps1` has not granted after 60 seconds, the run joins `lan1` too, and the first
  grant wins.
- On the LAN, `vps1` estimates 4 minutes and `lan1` is free. That is past the grace, so rule 2
  joins both at once. `lan1` grants first, and the first run there is a cold one. The next run
  gets the grace on `lan1`.
- Off the LAN, `lan1` does not answer in 3 seconds and is skipped. `vps1` has a 2-minute
  queue, under a 600-second ceiling. Rule 3 joins `vps1`. With a 15-minute estimate it joins
  `vps1` the same way, and the ceiling ends the wait after 600 seconds with no grant.
- Off the LAN, `vps1` is down, and `devbox rent up runpod` made this checkout's pod earlier.
  Rule 4 runs the gate on the pod.
- `devbox rent up digitalocean --count 2` added `do1` and `do2` to the list. Off the LAN,
  `vps1`, `do1` and `do2` are eligible, the run joins all three, and the first grant wins.

`devbox_select` in `client/libexec/devbox-targets` is a pure function of the probe answers,
so each rule is tested with probe lines and no network. It prints one `skip` line per target
that is not eligible, one `join` line per target that is, then the decision.

**Forcing one target.** `--target <name>` probes that one target and does not read the
unreachable cache. No affinity, no grace, no probe of another target while waiting (section
4.2) and no pod applies, and rules 2, 3, 5 and 6 apply to it alone, so the run
joins that target alone, after a wait for it to clear when it is unhealthy (section 4.3).
`--target runpod` uses this checkout's ready pod at once, and exits 2 with no ready pod, naming
`devbox rent up runpod`. A rented VM is forced by its target name, such as `--target do1`.
`--target hetzner` and `--target digitalocean` are unknown targets.

**The hint of a forced target that queues.** MEASURED on 2026-11-17: agents ran
`devbox run --target <host>` by habit while that host was saturated, with runs queued 4 to 9
minutes, and another host the checkout may use stood nearly idle. When the forced deployed
target's estimate is not `now`, the client probes every other target of `DEVBOX_TARGETS` once,
in parallel, under the probe's own limits and with the unreachable cache read. When one of them
fits now, by rule 2 of `devbox_select`, one line goes to stderr:

```
devbox: --target lan1 queues (estimate wait 300s); vps1 would start now. Drop --target to let devbox choose.
```

The line changes nothing: the run joins the forced target alone, as above. A probe that cannot
run, and a target that does not answer, end the hint with no line. A forced target whose
estimate is `now` costs no contact with another host.

### 4.1 Joining, and the first grant

`docs/pool.md` section 5 holds the steps and their reasons. In short, each join is a background
job with its own target:

1. `lock <wait> <lane slugs>` takes the first free lane of this worktree on that target, lane 1
   first, and holds it for as long as the session's stdin stays open.
2. `run` in hold mode takes a place in that target's queue. At the grant the pool prints
   `devbox-pool: held <granted> <want>` and waits for `go`.
3. The first `held` line the client reads wins. Every other join ends at once: a held grant gets
   `abort`, a queued run's session is dropped, and the lane lock closes.
4. On the granted target the client runs `ensure-workspace` for the locked lane, records the
   affinity, syncs, runs the setup, and sends `go` with the env header and the gate's stdin.

- **The ceiling.** `DEVBOX_MAX_QUEUE_WAIT` counts from the first join, the grace included. When
  it runs out with no grant, the client ends every join and applies rules 4 to 6.
- **The lane wait.** `DEVBOX_LOCK_WAIT` (3600 s, in the laptop's environment) bounds the lane
  wait on each target. A run that got no lane on any eligible target within it exits 4.
- **The probe while waiting.** While no join holds a grant, the client probes again, every
  `DEVBOX_REJOIN_SECONDS`, each target of `DEVBOX_TARGETS` it skipped as `unreachable` or
  `unhealthy`, and joins one that the answer makes eligible (section 4.2).
- **A rented VM is joined like a deployed target.** It runs the server half, and its lines in
  `.devbox.env` make it a target of rules 1 to 3. A pod keeps its place at rule 4: it has no
  pool, and runs the gate at once.
- **No central queue.** Each pool stays FIFO and the one authority for its own grants. A client
  that lists two of three targets joins two queues, and no host needs to know who lists what.

### 4.2 The targets a waiting run skipped

`docs/specs/2026-11-15-rejoin-skipped-targets-design.md` holds the decision. Selection runs
once, and a target can be skipped for a reason that lasts seconds: a probe that missed its
connect or answer limit on a loaded host, a health record a few seconds past its age limit, or
the unreachable cache, which skips a target for every run that starts in the next 60 seconds.
MEASURED: a run queued for minutes on one host whose cores were mostly busy, while other hosts
of its list stood nearly idle with no queue. That run never joined them.

- **Which targets.** Each skip carries a class (section 6). `unreachable` and `unhealthy`
  can pass within a run, so those targets are probed again. `auth` (the gate password or the
  host key), `handshake` and `client` (another protocol, or a probe line a host of this
  protocol wrote and this client cannot read), `requires` and `never` are final for the run:
  each is a repair, a deploy or a config change, and a second ask gets the same answer.
- **When.** Every `DEVBOX_REJOIN_SECONDS` (a key of `.devbox.env`, default 30, 0 turns it off),
  while no join holds a grant. Nothing is probed during the affinity grace, so the first pass
  comes after it. The probe is the one selection sends, and the unreachable cache is not read.
- **What.** `devbox_select` reads the answers as a list of their own, with no affinity, no
  grace and no pod. A target it joins is joined like any other, with its lane lock and then
  its queue in hold mode, after `==> devbox: <name> answered again, so this run joins it too`.
  A target that turned final is named once with its skip line and leaves the list. One that is
  still out is not named again.
- **The ceiling.** `DEVBOX_MAX_QUEUE_WAIT` counts from the first join, so a late join never
  extends the wait.
- **In the background.** A pass may take the open limit and two answer limits per target. It
  runs as a background job, so the wait loop reads a grant within 0.2 seconds. A grant, the
  ceiling or the exit ends a pass that is still running, with every process under it.
- **Not for one target.** `--target` probes no other target.

### 4.3 No eligible target, and one is unhealthy

A run that reached rule 6 exited 8 at once. MEASURED: hosts of one list crossed their disk
collector's trigger in the same minute, and each watchdog wrote `degraded disk` while the
collector ran. They were healthy again minutes later, and every gate started in that window
exited 8 with no wait. The agents that ran those gates read exit 8 as a failure.

- **When.** Rule 6, with at least one target skipped as `unhealthy`. A disk at the collector's
  trigger, swap past its limit, low memory, a broker restart and a health record a few seconds
  stale during a watchdog restart all clear by themselves.
- **A mix of classes.** The wait is worth it when at least one target could take the gate once
  it clears. The targets skipped as `unreachable` or `unhealthy` are probed again; a target in
  a final class (section 4.2) is named and never probed again. One target `requires` and one
  `unhealthy` waits for the second. One `requires` and one `unreachable` exits 8 at once, as
  before: a run whose every skip that can pass is `unreachable` is the cafe case, and a pod,
  the laptop or exit 3 answers it.
- **Rules 4 and 5 first.** A run that has a ready pod or can fall back to the laptop does that
  at once, and never waits here.
- **How.** The passes of section 4.2, every `DEVBOX_REJOIN_SECONDS`, and the first target that
  turns eligible is joined like any other. `DEVBOX_REJOIN_SECONDS=0` turns this wait off too.
  The run file of `devbox status` reads phase `wait`, with the targets it probes joined by `+`.
  A TERM still exits 143, and a cancel by a newer gate of the checkout still exits 14.
- **How long.** `DEVBOX_MAX_QUEUE_WAIT`, counted from the start of the wait, so a target joined
  during it queues under what is left. With no ceiling, 3600 seconds, the hour a queued run with
  no ceiling waits on a host before `DEVBOX_POOL_DEADLINE` ends it. When the wait runs out, the
  run exits 8 and names each target with the reason of its last probe.
- **What it prints.** One line when the wait starts, one when a target turns eligible, and
  nothing on the passes between:

```
==> devbox: no target can take this gate now, so this run waits up to 600s for one to clear, and probes lan1 vps1 again every 30s: lan1 skipped: degraded (disk 97%); vps1 skipped: degraded (disk 96%)
==> devbox: vps1 answered again, so this run joins it too
```

## 5. Affinity

Each target keeps its own copy of each worktree's workspace: the synced source,
`node_modules`, the virtualenv, the build cache and the Postgres database. A worktree that
already ran on a target has all of that there. Its next run syncs only the changed files and
skips most of `DEVBOX_SETUP`.

The same worktree on another target for the first time starts from nothing. It uploads the
whole checkout and runs the full `DEVBOX_SETUP`, which takes minutes. A client that took the
first grant alone would move a worktree between targets whenever one was busy, and pay that
full cost each time.

So the client records the last target in `$(git rev-parse --git-dir)/devbox/last-target`. It
writes the record when `ensure-workspace` on the granted target returns a DSN, because the
workspace exists there from then on, and a run whose gate fails still leaves a warm workspace.
The record is written by rename, and it names a target, not a lane. A record that is not a
target name, or that names a target no longer listed, is ignored. A rented VM is a listed
target, so it is recorded like any other, and a record of a VM whose lines `devbox rent down`
removed is ignored. A pod is never recorded.

**The grace.** When the affinity target is eligible and fits now, or estimates at most
`DEVBOX_AFFINITY_GRACE` seconds of queuing, the run joins it alone first. It joins every other
eligible target when the grace has passed with no grant, or when the affinity join ended. When
the affinity target is not eligible, has no record, or estimates more than the grace or
`unknown`, the run joins every eligible target at once. `DEVBOX_AFFINITY_GRACE` is a key of
`.devbox.env`, default 60 seconds, and 0 turns the grace off.

## 6. Skips are named, never silent

Every target the client passes over is printed with its reason, one line each. Then each
target it joins gets one line with the pool state the join rested on, and the grant gets one
line that names the target, the lane and every other target the run asked:

```
==> devbox: lan1 unreachable (no answer in 3s)
==> devbox: vps1 skipped: degraded (disk 96%)
==> devbox: waiting for a host: no grant after 10s
==> devbox: queuing on vps2: 30/32 tokens, 3/3 jobs, 1 waiting: about 240s of queuing
==> devbox: queuing on vps3: 16/16 tokens, 3/3 jobs, 0 waiting: about 30s of queuing
==> devbox: granted 12 tokens on vps3 lane 1 after 31s (also asked vps2)
```

**The join lines wait for a grant.** The client holds each join line, the affinity grace line
of section 5, the grace's end and the join of a target that answered again (section 4.2) until
`DEVBOX_JOIN_QUIET_SECONDS` after the first join (10 s, from the laptop's environment; 0 shows
each line at once). A grant within that time drops them and prints the grant line alone. With
no grant by then, one `==> devbox: waiting for a host: no grant after <n>s` line comes first,
then every held line as written above, and each later line at once. A refusal, a ceiling that
ends the joins and a TERM before any grant print the held lines too, ahead of their own line.
The grant line says `also asked`, so no line that reports a grant says `queued`. The `left this
run` line and the run file of `devbox status` are not held.

MEASURED: agents that ran gates read `queuing on <t>: no usable queue estimate, so this run
waits in its queue` and `waiting up to 60s on <t> alone` and told their operator the devbox was
busy. Every host stood mostly idle, and the grant came about 3 seconds later.

Those are hosts on `DEVBOX_ADMISSION=tokens`. A host that admits on pressure sends its
admission record, and its line names the rule and what the host judged in place of the token
figures, which decide nothing there. The running jobs and the idle CPU share against its limit
are always named; a pressure reading at or over its limit, a settle time not yet over and a
memory headroom that is short are named only when they hold:

```
==> devbox: queuing on vps2: admits on pressure, 3 jobs running, cpu idle 18.40% (at least 25%), 0 waiting: about 2s of queuing
==> devbox: queuing on vps3: admits on pressure, 1 job running, cpu idle 61.20% (at least 25%), the newest grant settles in 12s, 0 waiting: about 12s of queuing
==> devbox: queuing on vps4: admits on pressure, no job running, 0 waiting: the host admits this ask now
```

A line once read `12/8 tokens, 3/6 jobs, 0 waiting: this ask fits now` for a pressure host,
and the reader could not see that the token figures, and the job limit, decided nothing.

A join that ends without a grant prints `==> devbox: <name> left this run: <reason>`. When the
run exits without a target, the skip lines follow the refusal.

**A failure on every target keeps its own code.** A handshake mismatch or a
`DEVBOX_REQUIRES` failure skips one target. When it holds for every listed target, the run
exits 5 or 6 before rule 4 uses a pod, so the operator learns that a deploy is due. A pod never
hides that. The same rule covers three more cases:

- a refused gate password, or a host key off its pin, on every target exits 3;
- a `never` verdict on every target (no pool will ever hold `DEVBOX_MIN_TOKENS`) exits 8,
  whatever `DEVBOX_QUEUE_FULL_ACTION` says;
- at rule 6, a run where every target was unreachable exits 3. A mix with an `unhealthy`
  target waits first (section 4.3). Any other mix exits 8.

Two different failures are not "the same on every target", so they fall through to rules 4
to 6.

**The unreachable cache.** An unreachable result is kept for 60 seconds in the private runtime
directory. Back-to-back runs off the LAN do not each wait 3 seconds for a LAN-only target.

## 7. gc, doctor, compare

- **`devbox gc`** acts on every target in `DEVBOX_TARGETS`, in list order. Each target runs its
  own handshake, plan and `--yes` check. An unreachable target is printed as "not collected"
  and makes the exit non-zero, because the next gc depends on knowing which hosts were
  cleaned. The exit is the first non-zero code a target gave. The keep-list holds every lane
  from 1 to `DEVBOX_LANES` of each live worktree, so a lane above a lowered count is collected.
- **`devbox doctor`** prints one block per target: reachable, password accepted, the host key
  pin, the recorded key and whether it matches, protocol, health and pool, and then the CPU
  limit, the soft memory limit and the swap of the host. Each of those three is `ok`, or `skip`
  with the host's reason, never `ok` for a limit the host cannot set. A recorded key that
  does not match is a FAIL, with the `ssh-keygen -R` command that removes it. The health line
  reads the `probe` verb, so a target that doctor fails for its health is one that verify
  skips.
- **`devbox compare`** takes `--target <name>`. Without it, the remote gate runs as
  `devbox verify` runs it, on the first target that grants.

## 8. The watchdog

### 8.1 What it closes

Timers alone leave five gaps on a shared host:

| Gap | What happens without the watchdog |
|---|---|
| Nobody is told | a finding turns a unit red, and only `systemctl --failed` shows it |
| A leaked transaction | a backend `idle in transaction` that holds a lock blocks the gate that waits on it, and Postgres breaks nothing, because its deadlock detector looks for a cycle and the holder waits on nothing |
| A busy loop | a gate in a busy loop whose client is still attached keeps its grant. A hung test runner can spin for days at 100% of one core while an agent waits |
| A host-wide fault | Docker not answering, Postgres down or a full disk fails each gate one at a time, and the client keeps sending gates there |
| Delay | a detector that runs every 15 minutes adds 15 minutes to each rule |

### 8.2 The service

`server/systemd/devbox-watchdog.service` runs `devbox-runner watchdog`, `Type=notify`,
`WatchdogSec=180`, `Restart=always`. The loop runs every 30 seconds
(`DEVBOX_WATCHDOG_INTERVAL_SECONDS`, at most 60) and sends `WATCHDOG=1` after each complete
pass. A pass that hangs misses the ping, and systemd restarts the service.

Every docker call in the process runs under `timeout -k 5 20`, through a function that shadows
`docker`, so a docker CLI that ignores TERM gets KILL 5 seconds later. Each health check has
its own 10-second limit.

Every second pass also runs `devbox-runner reconcile --reclaim-files --reclaim-idle
--kill-orphans --restore-limits` as a background child, so that logic stays in one place.
`--restore-limits` writes back each workspace's `memory.high`, and the idle CPU limit of a
workspace no grant names (`docs/pool.md` sections 1.1 and 2.2). At most one reconcile
runs at a time. Run inline, its waits held the loop long enough that the health line went
stale and every client skipped a healthy host. A reconcile that runs past
`DEVBOX_WATCHDOG_RECONCILE_SECONDS` (300) gets TERM to its whole process tree, then KILL, and
an alert: a reconcile that never ends would otherwise stop orphan kills and cleanup for good.

**A watchdog that does not run fails the install.** Every client skips a host with no fresh
health line, so a host whose watchdog is down takes no gate. `server/install.sh` ends with
`provision: FAILED: <reason>` and exit 1 when systemd is missing, refuses the restart, or no
health line appears within 45 seconds.

### 8.3 What each pass does

**Health.** The pass checks `docker info`, `pg_isready` in the Postgres container, the last
broker check, root filesystem use against `DEVBOX_HEALTH_DISK_MAX_PCT` (default 95),
`MemAvailable` against `DEVBOX_HEALTH_MEM_MIN` (default
`1g`), swap in use against `DEVBOX_HEALTH_SWAP_MAX_PCT` (default 50) percent of the swap, and
that the pool directory can be listed. It writes `/run/devbox/health` by rename, as one line:
`<epoch> ok`, `<epoch> degraded <reason>` or `<epoch> down <reason>`.

- `degraded` means a gate may fail or run slow: disk at or over `DEVBOX_HEALTH_DISK_MAX_PCT`,
  low memory, swap in use past its limit (`swap 63%`, or `swap unreadable`), a broker that
  failed its check or restarted in the last 5 minutes. A host that keeps paging has a headroom
  too low for its gates (`docs/pool.md` section 2.3).
- Disk use from `DEVBOX_RESCUE_TRIGGER_PCT` up to that limit is `ok`, because `gc-rescue` is
  freeing it. The limit was once the trigger itself: hosts crossed it in the same minute,
  their rescue passes freed the disks minutes later, and every gate started in that window
  found no healthy host and exited 8. The limit must be above the trigger. `server/install.sh`
  refuses a pair that breaks this, and the watchdog degrades at 100% instead of a recorded
  limit at or below the trigger, and names both values in its journal.
- `down` means a gate will fail: Docker or Postgres does not answer, or the pool directory
  cannot be listed.
- A drained host is `degraded`, with the reason
  `drained by the operator since <UTC time>: <reason>`, while `/etc/devbox/drain` exists
  (`docs/pool.md` section 3.7). A drained host with a fault keeps the worse state, so a
  drained host whose Docker does not answer stays `down`. The drain needs no protocol change,
  because every client already skips a degraded host and prints its reason.
- The reason lists every fault, the drain first, then `down` faults, then `degraded` ones.

The client skips a target that is `degraded`, `down`, or whose health line is older than 90
seconds, which means the watchdog itself is not running.

**Lock waits.** A gate's backend that waits on a lock for more than
`DEVBOX_LOCK_WAIT_KILL_SECONDS` (300), where the blocker is `idle in transaction` for more than
the same time, in the same database and as the same workspace role, gets the blocker ended
with `pg_terminate_backend`. One statement finds and terminates, so a blocker that moved on is
never ended. An idle backend that blocks nothing is left alone, and so is an operator's
transaction in the admin database. The blocked gate then continues, or fails with the error
its suite gives for a lost connection. Both are better than a silent hour.

**Gate wall clock.** `DEVBOX_GATE_MAX_SECONDS` in `.devbox/config.env`, default 7200, at most
14400. The client passes it on the `run` verb, and the pool records it as the `max-seconds`
line of `meta/<pid>`. The pass stops a gate past its limit, counted from the meta file's `go`
line, the moment the client started the gate. A grant with no `go` line is still preparing, and
the pool's own prep limit bounds that time (`docs/pool.md` section 5.1), so this rule and the
next skip it.

**No progress.** The pass stops a gate whose workspace used less than
`DEVBOX_IDLE_CPU_PCT` (5) percent of one core for `DEVBOX_GATE_STALL_SECONDS` (1200), counted
from `go`. It reads
the CPU from the container's cgroup each pass. A reading that fails starts the window again,
and the journal names that run once, because a host whose cgroup path differs would otherwise
have the rule off for every gate in silence.

**The stop.** The watchdog does not signal a gate itself. It calls
`devbox-pool stop <pid> <starttime> <reason>`, which checks the pid and start time under the
pool lock, writes the reason to `/run/devbox-pool/stopped/<pid>.<starttime>`, and sends the run
TERM. The run stops its work, releases the grant, prints
`devbox-pool: the watchdog stopped this gate: <reason>` and exits 79. The client maps 79 to its
own exit 10 only when that line arrived, so a gate that exits 79 of its own keeps its code.

Exit 10 is not a test result. An agent must not rerun the gate unchanged in a loop.

**Alerts.** When `/etc/devbox/alert-url` exists, the pass POSTs one plain-text line on each
health change and on each gate it stops. `curl --config -` reads the URL from stdin, so the URL
never reaches an argv. At most one alert per kind per 10 minutes: a health change inside the
window is sent once the window is over, as the state the host is in then, and stops inside the
window are counted in the next alert. An alert counts as sent only when curl succeeded.

### 8.4 What stays as it was

- Reconcile run by hand reports and changes nothing unless a flag says otherwise.
- `--reclaim-db` stays the operator's flag for an idle-in-transaction backend that blocks no
  gate.
- The 12-hour orphan rule and the 30-minute orphaned-gate rule stay, and with a 30-second loop
  they act within a minute of their limit.
- Reconcile's stuck cap is `DEVBOX_MAX_GRANT_SECONDS`, or the grant's own max seconds when that
  is longer. A gate inside its own longer limit is the watchdog's to judge.

The stall rule can stop a gate that waits on the network for 20 minutes. The limit is a host
setting in `/etc/devbox/config`, so an operator moves it without a release.

## 9. Strict mode

A caller that reads the exit code as "the remote gate ran" sets `DEVBOX_STRICT=1` in the
environment of `devbox verify`. The "Strict mode" table of `docs/reference.md` gives the codes. With many
targets, every rule of that mode holds:

- **No local fallback.** A missing `.devbox.env`, a file that sets no `DEVBOX_TARGETS`, and
  rule 5 of section 4 each exit 64, and nothing runs. `--local` stays a
  person's choice.
- **The environment wins.** Each `DEVBOX_*` key of `.devbox.env` that the environment sets,
  `DEVBOX_TARGET_<NAME>`, `DEVBOX_TARGET_<NAME>_PASSWORD` and `DEVBOX_GATE_PASSWORD` included,
  replaces the file's line, and the loader checks it like the file's lines. A target list from
  the environment replaces the file's list. `RUNPOD_KEY`, `HCLOUD_TOKEN` and
  `DIGITALOCEAN_TOKEN` come only from the file.
- **Every refusal is marked as devbox's own.** The argument guards in the library leave
  through one exit, `devbox_guard_exit`, which sets the mark.
- **3 splits in two.** No target answered is 67, which a driver may retry. Every target refused
  the password or showed a host key off its pin is 75, which needs a person.
- **8 is 72**, `no-target`. It carries `::devbox-infra::queue` only when the queue is the cause.
- **The `run` verb's own connection.** When that ssh exits 255 with ssh's refusal on stderr,
  the run exits 75. With a connect error, it exits 67. A gate that exits 255 of its own prints
  no such line and keeps its code.
- **The watchdog's exit 10 is 76**, with `::devbox-infra::watchdog`.
- **The prep limit's exit 12 is 78**, with `::devbox-infra::prep-limit`. The pool released the
  grant before the gate started, so the code is never a test result.
