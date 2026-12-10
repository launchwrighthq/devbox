# Gate overload: a busy host waits, dead queue entries, one map per context

Date: 2026-11-16
Status: in-progress: D2 to D6 and D8 to D11 released in 4.2.0; the deploy of D1 to D6 and the proofs R5 to R7 are open
Subject: four fixes for gates that ran three to four times slower than their hosts allow,
queue entries that outlived their clients, and learned maps that worktrees reset for each other

## 1. Why

On 2026-11-16, several deployed targets of unequal size served gates from one laptop and
several projects. Most targets have a small core count, and one has several times as many
cores. `devbox status` and `devbox doctor` from a consumer measured this:

| Measure | Value |
|---|---|
| 15-minute load average of the small hosts | between 2.5 and 4 times their core count |
| CPU idle of the large host at the same moment | more than half, with free memory and an empty queue |
| Wall clock of the gates running on the small hosts | 45 to 75 minutes each |
| The same project's last full gate alone on the large host | about a third of that wall clock |
| Cores used by one gate | more than 4 times its grant, every core of its host |
| Gates of one project that finished in the hours before the measure | none |
| Queued entries on one small host whose client had exited | most of its queue, half an hour and more after the exit |
| Client versions pinned by that project's live worktrees | several |
| Test steps of that project's records that day that ran in full | about 4 in 10 |

One caller wrapped `devbox run` in a `timeout` of under half an hour. The run waited most of
that time in a full host's queue, got a grant on the large host just before the limit, and was
killed. It
printed nothing while it waited, so its caller read the wait as a hang.

### 1.1 The causes

1. **Nothing caps the load of a host.** The CPU limit was off on every target, because a gate
   held to its grant ran on few cores while its host stood idle. Every target ran pressure
   admission, which then read no job limit
   (`docs/pool.md`, `_pressure_admits`). A later change on `main` holds `DEVBOX_MAX_JOBS` under
   pressure again, which bounds the count and not the cores. Pressure admission lets the next gate in when 25% of all
   cores were idle over about 10 seconds and the newest grant is 30 seconds old. A new gate uses
   few cores while it syncs, seeds and runs its setup. So a host lets a second, third and fourth
   gate in before the first one reaches its test steps. Then every gate wants every core.
2. **The worker hint promises more cores than the host has.** `_worker_hint` gives each grant
   the cores divided by the running jobs plus one, at the moment of the grant. The first gate on
   an empty host gets every core, the second half of them, the third a third. Three gates then
   start 1.8 times as many workers as the host has cores, before a type checker or a linter
   starts its own threads.
3. **The first grant wins, from any host.** A run waits in the queue of every eligible target
   and takes the first grant (`docs/specs/2026-11-13-late-binding-queue-design.md`, D1). A full
   host grants at a short idle moment, and the run stays there for the whole gate, while a host
   with free cores would run it two to three times as fast. The rule is right only when every
   grant is a good one, and cause 1 makes some grants bad.
4. **A queued entry outlives its client.** While a run queues, `devbox-pool` watches the sshd
   session process that gate-root names in `DEVBOX_POOL_WATCH_PID`, and it ends the entry when
   that process exits. That process exits only when the TCP connection ends. Section 10 (P1)
   measured that sshd already ends a silent connection after about 6 minutes, and that each
   queued run holds its own connection with one channel. An entry therefore lives for as long as
   the laptop-side ssh process of its join lives and answers, which fits an ssh process that
   outlived the client that started it. A dead entry at the head of a queue is granted, and the
   grant then waits up to `DEVBOX_HOLD_PREP_SECONDS` (900 s by default) for a `go` that never
   comes.
5. **One map per step, shared by every worktree.** `<git common dir>/devbox/maps/<step>.map` holds
   one context: the base hash of the step key (client version, config, step line, forwarded
   values) and the setup key. `devbox_map_update` under another context resets the run id of
   every file that did not run, and `devbox_map_select` returns 3 for another base, which runs
   the step in full. Two worktrees on two client versions therefore reset each other's map on
   every gate, and each one runs its runner steps in full. Cause 5 multiplies the work that
   causes 1 to 4 then pack onto too few cores.

## 2. The decisions

- **D1. A stopgap on the small hosts, in the operator's deployment directory.** Each small
  target's file sets `DEVBOX_ADMIT_CPU_IDLE=50` and `DEVBOX_ADMIT_SETTLE=120`, and writes
  `DEVBOX_ADMISSION=pressure` out where it is missing. No devbox change. Section 3.
- **D2. A queued run leaves the queue when its stdin ends.** The channel ending is the signal,
  whether or not the sshd session process lives. Section 4.
- **D3. The host's sshd ends a connection whose client stopped answering**, for the gate
  account, within 60 seconds. Section 4.
- **D4. A busy host waits before it grants, and the wait grows as its free cores shrink.**
  Section 5.
- **D5. The probe and the queue estimate count the wait of D4**, so the client's "fits now"
  and the host's grant agree. Section 5.
- **D6. One config key sets the longest wait, and 0 turns D4 off.** Section 5.
- **D8. One learned map per step and context.** Section 6.
- **D9. At most 8 context maps per step.** Section 6.
- **D10. A new client never touches a legacy map.** Section 6.
- **D11. The client version leaves the map.** Section 6.

D4 to D6 replace a host priority. No target is named anywhere, and no list is kept by hand. A
host with no job grants at once, as today. Among busy hosts, the one with the most free cores
grants first, and the first grant still wins. No host refuses work that it would grant today:
it grants it later, and only while another host may grant first.

An earlier draft had a host admit a gate only when its committed cores covered the measured
demand of that gate. The operator rejected it, because it keeps a host idle while gates queue.

## 3. D1: the stopgap

The operator edits each small target's file in the deployment directory:

```
DEVBOX_ADMISSION=pressure
DEVBOX_ADMIT_CPU_IDLE=50
DEVBOX_ADMIT_SETTLE=120
```

Then `./deploy <targets> --dry-run` and `--yes` in that directory, or a push that its CI deploys.
The image does not change, so the deploy rewrites `/etc/devbox/config` and keeps every workspace.
A queued run reads a changed config on its next pass, so no running gate restarts.

`devbox doctor` from a consumer then prints `at least 50` and `settle 120s` for each small
host. A gate waits longer in a queue, and runs faster once granted. D1 is a tuning of the rule
that cause 1 names, so it narrows the overload and does not end it. When D4 is deployed and
proven, the operator decides whether D1's values stay.

## 4. D2 and D3: a queued entry ends with its client

**D2.** The client writes to a join's stdin only after the host printed
`devbox-pool: held <granted> <want>` (`client/libexec/devbox-verify`, `join_job`). While a run
queues, the host side of that stdin reaches its end when the channel closes: the client exited,
the client killed that join's ssh after another target granted, or sshd closed the connection.

`devbox-pool run --hold` tests its stdin on every pass of its queue loop. At the end of stdin
it removes its ticket, prints `devbox-pool: the client of this queued run is gone, so its
ticket goes` on stderr and exits 0, as an `abort` does. The queue reads at most one whole line
before the grant, keeps it, and the hold takes it as its answer after the grant, as it does
today. After that line the queue still tests for the end of stdin, because a client writes
`abort` and then closes. The watcher of
`DEVBOX_POOL_WATCH_PID` stays, because it also covers a run that is not under `--hold`.

D2 ends the entry of section 1.1 cause 4 because the write end of each join's stdin closes as
the client dies. Only the client's main shell holds that write end: each join job closes the
join descriptors when it starts, and ssh closes every descriptor above 2. After a `kill -KILL`
of the client, the ssh of each join lives on, and its stdin reaches its end, which the host
reads under D2.

**D3.** The `Match User devbox-gate` block that `server/install.sh` writes gains:

```
    ClientAliveInterval 15
    ClientAliveCountMax 4
```

sshd then ends a gate connection whose client sent no answer for 60 seconds: a laptop that
slept, lost its network or lost power. The hosts of section 1 end it after about 6 minutes
today, through a value in the global sshd config that `install.sh` does not own. The `Match`
block makes the 60 seconds hold on every host that `install.sh` installs. Its channels close,
and D2 ends each queued run on them. A gate that is running ends through the same close, as the
HUP trap of `devbox-pool` does today. `install.sh` already checks the block with `sshd -t` and
restores the old file when sshd refuses it.

## 5. D4 to D6: a busy host waits by its free cores

### 5.1 The wait

- **D4.** Under `DEVBOX_ADMISSION=pressure`, a host with no job grants the head at once, as
  today. With a job running, the head is granted only when every existing rule passes (memory,
  settle, pressure, the idle share of `DEVBOX_ADMIT_CPU_IDLE`) and the head has queued for at
  least its wait.
- The free cores are the idle share the rule already reads over about 10 seconds, times the
  core count, rounded down.
- The wait of the head is `DEVBOX_ADMIT_BUSY_DELAY` times the missing share of its want:

  ```
  missing = max(0, want - free cores)
  wait    = DEVBOX_ADMIT_BUSY_DELAY * missing / want    (whole seconds, rounded down)
  ```

  A host with the run's whole want free waits 0 seconds. A host with no free core waits the
  full `DEVBOX_ADMIT_BUSY_DELAY`.
- The queued time counts from the ticket's arrival, so the wait overlaps the settle time and
  every other wait. The pool reads the idle share again on every pass, so the wait shrinks as
  the host frees cores, and grows when its load rises.
- When another target grants first, the client ends this target's join, and D2 removes the
  ticket. Nothing else changes in the client.
- The queue stays first in, first out. `DEVBOX_ADMISSION=tokens` stays the rollback, untouched.

### 5.2 The probe, the estimate and the config

- **D5.** The probe answers `now` only when the head would be granted this pass, with its wait
  passed. Otherwise it answers `wait <seconds>` with at least the wait that is left.
  `queue-estimate` grants each ticket no earlier than the later of the settle end and its
  arrival plus its wait. `snapshot` takes no idle reading, so its simulation counts as free the
  cores not yet promised to running jobs. The probe line,
  `devbox_admission_line` and every field the client parses keep their format, so the protocol
  stays.
- **D6.** `DEVBOX_ADMIT_BUSY_DELAY` is a whole number of seconds, 60 by default, and 0 restores
  today's rule. `server/install.sh` records it with the other admission keys,
  `infra/read.sh` accepts it in a target file, and `infra/template/targets/example.env.example`
  documents it, and `deploy.sh` passes it to the host. `devbox-pool admission`, the
  `devbox-pool status` line and the `doctor` text name the free cores, the head's want and its
  wait that is left, and the fits or waits verdict of `status` counts that wait.

### 5.3 An example

Four busy hosts, a neutral example. Three have 12 cores each,
at 60%, 30% and 5% idle. A fourth has 32 cores at 1% idle. For a run with a want of 16 and a
`DEVBOX_ADMIT_BUSY_DELAY` of 60:

| Host | Free cores | Wait | Outcome |
|---|---|---|---|
| 12 cores, 60% idle | 7 | 33 s | grants first |
| 12 cores, 30% idle | 3 | 48 s | the run has left before the wait passes |
| 12 cores, 5% idle | 0 | 60 s | refuses on its idle share, as today |
| 32 cores, 1% idle | 0 | 60 s | refuses on its idle share, as today |

When the 32-core host stands 70% idle with jobs running, it has 22 free cores and a wait of 0
seconds. It grants before every crowded small host, with no rule that names it.

## 6. D8 to D11: one map per context

- **D8.** The map of a step under one context is `<git common dir>/devbox/maps/<step>.<ctx>.map`.
  `<ctx>` is the first 16 hex digits of a sha256 that has two shapes:
  - **A runner step** (`runner=`) hashes its map base (D11), a newline, the setup key and a
    newline: the two values its `context` line holds, and the two whose change makes
    `devbox_map_select` return 3.
  - **A step with no runner** hashes its trace base (D11: the trace format, the config and the
    step line) and a newline. That is the value that decides whether such a step's own trace is
    still valid (learned-selection D4). It leaves out the setup key and the forwarded values on
    purpose. With them in, a lock file edit would give a lint or a type check a map with no
    learned inputs, so it would run in full and under `strace`, several times as long
    (learned-selection P3), and the D4a rule that its key holds the setup key only after a read
    under a setup output would break.

  A step name matches
  `^[a-z0-9][a-z0-9:_-]*$` (`devbox-steps-file`), so it holds no dot, and the name parses
  without doubt. The file format does not change, and its `context` line stays as a check.
- Every reader and writer of `devbox-map` takes the context: `devbox_map_update`,
  `devbox_map_select`, `devbox_map_step_inputs`, `devbox_map_state`, `devbox_map_step_traced`,
  `devbox_map_untraced`, `devbox_map_test_files`, `devbox_map_reads_setup`,
  `devbox_map_context` and `devbox_map_step_run`. The plan computes the base of each step and the
  setup key of every step before it reads any map, also under `--step`, because
  `_devbox_plan_test_sets` reads the maps of every step that shares a runner.
- A run under one context never reads or writes the map of another. Two worktrees on two
  client versions each keep their own passes, and each carries and selects on its own map. Two
  worktrees with two lock files keep separate maps for their runner steps.
- For a runner step, a lock file change starts a new map, and the step runs in full once and is
  traced. Today `devbox_map_select` already returns 3 for that change when the map holds a
  `setup` read, which every map of a JavaScript or Python runner step holds, so the full run is
  no new cost there. A step with no runner keeps its map over a lock file change, and carries
  as learned-selection D4a says.
- **D9.** After a write, `devbox-map` removes the oldest maps of that step by modification time
  until 8 remain, among the names that match `<step>.<16 hex digits>.map` alone. The maps of one
  measured project held tens of megabytes in all, so 8 contexts bound the directory to eight
  times that.
- **D10.** A client of this version never reads, writes, renames or removes a legacy
  `<step>.map`, because a worktree on an older client still reads and writes that file. A
  legacy map's context hashes the client `VERSION`, and no context of D11 does, so no legacy
  map could ever match one: a seed from it would be code that never runs. Each step learns its
  map again once after the upgrade.
- **D11. The client version leaves the map.** Two values hashed the client `VERSION`, and
  each one threw learned work away at every release, a patch included:
  - the base of the map context, which `devbox_map_select` compares and `devbox_map_update`
    resets the run ids on;
  - the trace base, the `<traced under>` of a step line, which traces a step with no runner
    again when it changes.

  Both hash `DEVBOX_TRACE_FORMAT` in place of the version: one integer in
  `client/libexec/devbox-map`, 1 at this release. A release bumps it when the trace, the map
  format or the meaning of a recorded read changes, as the 4.0.1 change that dropped the reads
  of `.git-common/` did. The map base is then the hash of the trace format, the config, the step
  line and the forwarded values, and the trace base the hash of the trace format, the config and
  the step line. The `context` line of a map holds the map base.

  The step key that carries a record keeps the client version. A release therefore still runs
  each step once instead of carrying an older client's pass, but a runner step then selects on
  its kept map: it runs the test files that a changed file reaches, and carries with
  `no test read a changed file` when none is reached. A step with no runner runs once, with no
  trace.

## 7. Halves, protocol and version

| Decision | Half | Files |
|---|---|---|
| D1 | the operator's deployment directory | no devbox file |
| D2 | host | `server/bin/devbox-pool` |
| D3 | host | `server/install.sh` |
| D4 to D6 | host, and the operator files | `server/bin/devbox-pool`, `server/install.sh`, `deploy.sh`, `infra/read.sh`, `infra/template/targets/example.env.example`, `docs/pool.md`, `README.md` |
| D8 to D11 | laptop | `client/libexec/devbox-map`, `client/libexec/devbox-plan` |

No verb gains or loses a word, no answer changes its format, and `lib/devbox-lib.sh` does not
change. `DEVBOX_PROTOCOL_VERSION` stays 4. D2 to D6 and D8 to D11 ship in the minor release
4.2.0, because D6 adds a host config key. The host half needs a
redeploy of every target. A consumer gets D8 to D11 when it bumps its pin. Clients of 4.x and
4.2.0 work against hosts of 4.x and 4.2.0 in every pairing, and worktrees on 4.2.0 or later and on an
older pin share a checkout safely, by D10.

No new refusal, so no new exit code. D2's exit 0 is the code an `abort` already has.

## 8. What this does not do

- **No host priority and no host list.** A hand-kept order goes stale the day a host changes.
- **No admission by measured demand.** The operator rejected it (section 2).
- **No change to the worker hint.** Cause 2 stays. One gate used every core of its host, many
  times its grant, during the measure of section 10. That is a separate spec.
- **No CPU limit.** `DEVBOX_CPU_LIMIT` stays an operator choice.
- **No backfill.** A small run never passes a large head in one host's queue.
- **No change to a project's gate.** A project that runs fewer steps lowers the load, and that
  work belongs to the project.

## 9. Risks

- **Every host busy costs up to one wait.** When no host has room, every gate starts up to
  `DEVBOX_ADMIT_BUSY_DELAY` later than today. With 60 seconds, that is small beside gates of
  45 to 75 minutes.
- **Two hosts with the whole want free tie at 0 seconds.** The first grant then wins as today.
  Both hosts have room for the run's want, so neither grant is a bad one.
- **The idle share is a 10-second reading.** A gate in its setup reads light, so a host can
  look freer than it is. The settle time and D1 bound that, as today.
- **A single target gains nothing and loses up to one wait** while it runs a job. An operator
  with one target sets `DEVBOX_ADMIT_BUSY_DELAY=0`.

## 10. Proofs

- **P1. Why queued entries outlived their clients.** Measured read-only on every target on
  2026-11-16. On every host, the gate account's effective sshd settings carry
  a keepalive of several minutes from the host's global sshd config, and
  the journal shows sshd closing the sessions of a laptop that left the network 6 to 12 minutes
  later. Each queued run holds its own connection with one channel. So neither a silent
  connection nor a shared one holds an entry for half an hour. The path consistent with this
  is a laptop-side ssh process of the run that outlived its client and kept answering. No dead
  entry existed at the measure, so that path is inferred, not observed.

## 11. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| P1 | the path that kept a queued entry after its client exited is measured and recorded | section 10 holds the measure | merged |
| D1 | each small target admits only at 50% idle cores and a 120 s settle | `devbox doctor` from a consumer prints `at least 50` and `settle 120s` for each small target | proven |
| D2 | a queued `run --hold` whose stdin ends removes its ticket and exits 0 within one queue pass, also while its watched session process lives | a test queues a run behind a held grant with a live fake session pid, closes its stdin, and finds the ticket gone and exit 0 | merged |
| D2a | a line written to stdin before the grant is acted on by the hold after the grant | a test writes `abort` while the run queues, then frees the head, and finds the grant released at once | merged |
| D2b | when the client dies, the stdin of each of its queued joins reaches its end on the host | a test kills a client with queued joins and finds each ticket gone | merged |
| D3 | the gate account's sshd block sets `ClientAliveInterval 15` and `ClientAliveCountMax 4` | a test reads the block `install.sh` writes; on a host, `sshd -T -C user=devbox-gate` prints both values | deployed |
| D4 | under pressure with a job running, the head is granted only after it queued for `DEVBOX_ADMIT_BUSY_DELAY` times its missing share of its want, besides every existing rule | a test with a fake `/proc/stat` grants at the computed second and not before, for 0, some and all cores free | merged |
| D4a | a host with no job grants the head at once, whatever its wait would be | a test with no job and a full delay | merged |
| D4b | the wait follows the idle share of each pass, so a host that frees cores grants sooner | a test raises the idle share while the head waits | merged |
| D5 | the probe answers `now` only when the head would be granted this pass, and `queue-estimate` adds the wait that is left | a test probes a busy host for a want that is free and one that is not, and estimates behind a ticket that is still inside its wait | merged |
| D5a | the probe line and the admission record keep their format | `lib/devbox-lib.sh` is byte-identical to the 4.1.3 tag, and the client parse tests pass unchanged | merged |
| D6 | `DEVBOX_ADMIT_BUSY_DELAY` defaults to 60, 0 restores today's rule, and install, the target file reader, the template and the doctor text carry it | tests of install, `infra/read.sh` and the doctor line; a pool test with 0 | merged |
| D8 | each step keeps one map per context, and gates that alternate between two client versions keep each context's passes | a test runs two contexts in turn and finds each map's run ids intact and the second gate of each context selecting, not running in full | merged |
| D8a | every map reader reads the map of the run's own context | a test with two context maps of one step checks each reader | merged |
| D8b | a runner step's context holds the setup key, and a step with no runner keeps its map and carries over a lock file edit when it read nothing under a setup output | `tests/test-select.sh` keeps its D4a check green, and a new case finds a runner step on a new map after the same edit | merged |
| D9 | a step keeps at most 8 context maps, the oldest removed after a write, and no other file is removed | a test writes 10 contexts beside a legacy map and a file of a step whose name is a prefix | merged |
| D10 | the new client never reads, writes, renames or removes `<step>.map` | a test runs a gate beside a legacy map and finds it byte-identical and unused | merged |
| D11 | a client of another `VERSION` and the same `DEVBOX_TRACE_FORMAT` keeps every map: a runner step selects on it, and a step with no runner is not traced again | a test plans one tree under two `VERSION` values and finds the same map file, a `selected` runner step and no `trace 1` for a lint step | merged |
| D11a | a change of `DEVBOX_TRACE_FORMAT` starts new maps and traces again | the same test with the format raised by one | merged |
| R1 | `DEVBOX_PROTOCOL_VERSION` stays 4, and D2 to D6 and D8 to D11 ship in 4.2.0 | `tests/test-version-agreement.sh` and `VERSION` | released |
| R2 | `docs/pool.md` describes the busy wait and the queued run's end at the end of its stdin, and the learned-selection spec's section 5.5 points to section 6 here | read both | merged |
| R3 | `README.md` and `packaging/client/README.md` name one map per context | read both | merged |
| R4 | the `AGENTS.md` layout rows of `devbox-pool`, `install.sh`, `infra/read.sh` and `devbox-map` state the new behaviour | read the table | merged |
| R5 | every target runs 4.2.0, and `devbox doctor` from a consumer prints the busy wait of each | doctor from a consumer | proven |
| R6 | with gates queued on several busy targets, a new gate runs on the target with the most free cores | `devbox status` during a day with four or more gates at once | proven |
| R7 | no queued entry lives more than 90 s after its client exited | kill a queued client and read `devbox status` 90 s later | proven |
