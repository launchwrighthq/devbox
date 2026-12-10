# A memory budget across the parallel steps of a gate

Date: 2026-11-16
Status: in-progress. D1 to D5 and R1 are built on a branch with the gate green, D3b and D7 on a later branch; R2 to R4 wait for the release and R5 for a real gate.
Subject: the step runner starts a step only while the memory it may need fits what the running steps leave of the workspace

Status note: R1 holds for the environment, which cannot set DEVBOX_STEP_MEMORY. A `.devbox.env`
line of it is refused as an unknown key, as a `DEVBOX_WORKER_MEMORY` line there is, rather than
ignored. The runner reads `DEVBOX_MEMINFO` in place of `/proc/meminfo` when it is set, so a test
can show a machine with no readable memory (D1). The plan carries `memory=` as one
`memory <step> <bytes>` line after the `test` lines, so the 9-field step line is unchanged.

The step runner (`client/share/steps/devbox-steps`, learned-selection spec section 7) holds
runner steps by tokens alone and never holds a step without a runner. Memory caps the workers
inside one step, and nothing sums memory across the steps that run together. This spec adds
that sum. It continues section 7 of `docs/specs/2026-11-14-learned-selection-design.md`.

## 1. Why

MEASURED on 2026-11-16, one consumer's full gate on a host that admits on pressure, in one
workspace with a soft memory limit (`memory.high`):

- With a grant as large as the host's core count, one runner step per token started at once,
  beside the steps without a runner, which are never held. About a quarter of the steps
  failed on test and hook timeouts, and each failing step ran many times its timeout.
- With a grant of a few tokens of the same suite, a few steps still failed, most of them on
  install timeouts.
- A live gate with a large grant spent about a third of its wall clock in memory PSI `full`,
  read thousands of `memory.events high`, refaulted most of its workspace memory back from
  swap, and had `cpu.max` at `max` with no throttling. The host used only a few of its cores.
- One test file took about nine times as long inside the full gate as alone in a
  workspace.

So the processes waited on reclaim and swap, not on CPU. More tokens made it worse: each
token started one more test process in the same memory.

## 2. What the code does today

`step_workers` (section 7 of the learned-selection spec) gives a runner step
`min(tokens / running runner steps, (workspace memory - 4 GiB) / DEVBOX_WORKER_MEMORY, files)`
workers. The memory term is the WHOLE workspace for EACH step, so every step read the
whole workspace as its own. The start loop holds a runner step only while `runners >= TOKENS`.
A step without a runner starts as soon as its `after=` steps end.

## 3. The decision

### 3.1 D1. A budget, read once

The budget is the workspace limit the runner already reads (`memory.max`, else
`memory.high`, else `MemTotal`) less the same 4 GiB reserve. A machine with no readable limit
has no budget, and the runner behaves as today.

### 3.2 D2. Every step reserves memory while it runs

- A runner step reserves `workers × DEVBOX_WORKER_MEMORY` (1536M by default).
- A step without a runner reserves its `memory=` value (D4), else `DEVBOX_STEP_MEMORY` from
  the committed `.devbox/config.env`, 2G by default.
- The reservation is released when the step ends.

The reservation is an estimate the project states. It is never a limit: the kernel still
enforces only the workspace limit, as today.

### 3.3 D3. A step starts only while its reservation fits

The start loop adds one condition beside the token hold: a step starts when its reservation
fits the budget less the reservations of the running steps. A runner step that does not fit
with its token share starts with fewer workers, down to the count that fits, and at least one.
A step that does not fit with one worker, or a step without a runner that does not fit, waits
for a running step to end.

When no step runs, the next ready step starts whatever its reservation, so a reservation
larger than the whole budget cannot deadlock the gate.

The ready runner steps start first, then the steps without a runner, and the plan order
decides within each kind. A runner step's fair share is `step_workers`: the grant and the
budget each split over the runner steps that start or run, divided by its worker memory,
capped by its file count. The steps without a runner take what the runner steps leave.
MEASURED on 2026-11-19: in plan order, a gate's short steps without a runner started first
and reserved most of the budget, and the vitest step started with the 2 workers left. The
short steps ended within minutes. The vitest step kept 2 workers for over an hour on a grant
several times as large, and a pytest step of the same gate also ran `-n 2` to its end, while
most of the host's cores stood idle. vitest and pytest-xdist fix their worker count when they start.

### 3.4 D4. `memory=` in `.devbox/steps`

A step line may carry `memory=<size>`, a whole number with `K`, `M` or `G`, as
`DEVBOX_WORKER_MEMORY` is written. On a runner step it is the memory of one worker of that
step and replaces `DEVBOX_WORKER_MEMORY` for it. On a step without a runner it is the step's
reservation. A value that is not a size is refused by line number with exit 2, as every
other key of `.devbox/steps` is.

### 3.5 D5. The runner says why a step waits

The first time a step waits for memory, the runner prints one line:
`<n> steps wait for memory: <free> of <budget> free, <name> needs <size>`. The progress line
of each step that starts names its reservation.

### 3.6 D6. Rejected: learning each step's peak

A per-step peak would need a cgroup per step inside the workspace or a sampler beside each
step. Both are host-side work that the protocol would carry. The stated reservation solves
the measured failure on the client alone, and a later spec can learn the values.

### 3.7 D7. A runner step below its fair share runs in waves

A runner step that starts with W workers below its fair share F, and has a file list (its
selected, narrowed or resumed list, else its test lines), runs its files in waves. Each wave is
one run of the step command over a slice of the files, through the batches of a long list, with
the workers that fit when the wave starts. The runner starts the next wave before any other
step, once the last one ended.

A wave below the fair share runs `ceil(N × W / (4 × F))` of the step's N files, and at least W,
so every such wave lasts about a quarter of the step's length at its fair share. A wave at the
fair share, and the eighth wave, run every file left, so a step starts its runner 8 times at
most. The plan carries no seconds per file, so a file counts as one unit of work; a later
change may weigh the slices by the record's seconds through a plan line. A step at its fair
share, a step with no file list and a command that sets its own worker count run in one go.

The step keeps one log, one ledger `start` and one end, one trace folder, and one result. Every
wave runs after one fails, and the step's code is the first failed wave's, as with batches.

## 4. Which half it touches, and the version effect

The laptop alone: `client/share/steps/devbox-steps`, `client/libexec/devbox-steps-file`,
`client/libexec/devbox-config` (the new key) and the plan line that carries a step's
attributes to the runner (`client/libexec/devbox-plan`). The runner is written into the
workspace by the same client that wrote the plan, so the plan line may change without a
protocol bump. `lib/devbox-lib.sh` and `DEVBOX_PROTOCOL_VERSION` stay. The release is a
minor (a new key). No consumer must bump; one that sets nothing gets the 2G default for each
step without a runner, so its widest gate starts fewer steps at once than today.

## 5. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| D1 | the budget is the workspace limit less 4 GiB, and a machine with no readable limit holds no step by memory | a test with a fake cgroup of 16 GiB finds a 12 GiB budget, and one with no cgroup file and no meminfo holds nothing | merged |
| D2 | a running runner step reserves its workers times its worker memory, and a step without a runner reserves its memory= value, else DEVBOX_STEP_MEMORY, else 2G | a test plans three steps and reads each reservation from the progress lines | merged |
| D3 | a step starts only while its reservation fits what the running steps leave, a runner step shrinks its workers to fit first, and the first step starts whatever its size | a test with a 6 GiB budget and four 2G steps finds at most three running at once, and one 8G step alone still starts | merged |
| D3b | the ready runner steps start before the steps without a runner, each with the grant and the budget split over the runner steps that start or run | a test plans four 2G short steps before one runner step in a 12 GiB budget and finds the runner step started first with 4 workers, and two runner steps in a 6 GiB budget each get 2 workers and run at once | merged |
| D7 | a runner step with a file list that starts below its fair share runs its files in waves, each with the workers that fit when it starts, every file once, and its code is the first failed wave's; a step at its fair share runs in one go | `tests/test-steps-batches.sh` finds wave 1 with 2 of 4 workers over 5 of 40 files, a last wave with 4, every file once, a failed wave's code 1, the trace and the ledger of every wave, and one call with no memory pressure | merged |
| D4 | `memory=<size>` is read from `.devbox/steps`, and a value that is not a size is refused by line number with exit 2 | a test of `memory=lots` finds exit 2 and the line number | merged |
| D5 | the first wait for memory prints one line with the free memory, the budget and the step's need | a test finds the line once, however many steps wait | merged |
| R1 | DEVBOX_STEP_MEMORY is read from the committed `.devbox/config.env` alone, as DEVBOX_WORKER_MEMORY is | a test that sets it in `.devbox.env` finds it ignored | merged |
| R2 | `README.md` documents `memory=`, DEVBOX_STEP_MEMORY and the wait line | the README names all three | released |
| R3 | `packaging/client/README.md`, the client page, names `memory=` | the exported README names it | released |
| R4 | the release changes neither `lib/devbox-lib.sh` nor the protocol | the library is byte-identical to the last tag | released |
| R5 | a real gate of the consumer measured in section 1, with no memory= set, ends with fewer timeouts than the run measured in section 1 | the record of that gate | proven |
