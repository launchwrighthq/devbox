# TODO

Work this repository knows it needs and has not done. Each entry states the gap, the evidence
that it is real, and what closing it looks like. An entry leaves this file when it ships or
when it is recorded as a decision in a spec.

For work that is designed but not built, see `docs/specs/`. For behaviour that is working as
intended but has a sharp edge, see the Known limitations section of `docs/reference.md`.

## Prove the probe manifest on a host is the one this repository ships

**The gap.** `server/install.sh` now deploys the probe manifest, `base.probe` and every
`features/<name>.probe`, to `/usr/local/lib/devbox/workspace` on the host. Nothing afterwards
proves the deployed copy is still the source.

The shared library gets three separate protections for exactly this property, and the manifest
gets none of them.

| The library has | The manifest has |
|---|---|
| `tests/test-shipped-lib-identity.sh` asserts one `devbox-lib.sh` exists in the repository | nothing counts the probe files |
| the same test asserts install.sh deploys THAT path to the path every executable reads | nothing asserts the two `deploy_file` calls for the probes |
| `devbox-runner version` answers a sha256 of the library it loaded, so a host copy edited in place fails the handshake | nothing fingerprints a probe file, on either machine |

`deploy_file` compares sha256 before it copies, so the copies agree the moment a deployment
runs. They can disagree from the next minute on. A probe edited on the host, or a host that
missed a deployment, makes `devbox-image-check` report `ok` for a tool the image does not
carry, or FAIL for one it does. Both packages carry a third copy: `package.json` ships
`server/` and `pyproject.toml` force-includes `server` into `devbox_client/server`, and no
test opens either artifact to compare the probes the way it already compares the library.

**Why it matters as much as the library does.** A probe file decides whether a gate is allowed
to run at all. A drifted probe is a green over less code than the local gate covers, which is
the failure `devbox-image-check` exists to stop, arriving through the check's own inputs.

**What to build.**

- Assert the deploy lines, the way the library's are asserted: `install.sh` deploys
  `$ROOT/server/workspace/base.probe` to `/usr/local/lib/devbox/workspace/base.probe`, and each
  `features/*.probe` beside it.
- Compare the copies inside the built npm tarball and the built wheel against the source, file
  by file, in `tests/test-shipped-lib-identity.sh` or a sibling that follows its shape.
- Decide whether a deployed manifest needs a fingerprint at run time. The library has one
  because a client and a server that disagree corrupt data silently. A drifted probe produces
  a loud wrong answer instead, so this is the weakest of the three and the one worth arguing
  about before building.

## Link `deploy.sh` to the line of `install.sh` it parses

**The gap.** `deploy.sh` reuses install.sh's image resolver by running its dry run and reading
one formatted line back:

```bash
image_line="$(printf '%s\n' "$resolve_out" | sed -n 's/^    workspace image: //p' | head -1)"
```

`server/install.sh` prints that line:

```bash
echo "    workspace image: $image ($image_source)"
```

The reuse is the right call. `resolve_workspace_image` is what stops a re-provision renaming
the image out from under a live box, and a second copy of it is the drift this repository
exists to prevent. The cost is that four leading spaces, the words `workspace image:` and the
trailing `(source)` are now a protocol between two programs, held together by nothing the
shell can check. Reindent that `echo`, or shorten it to `image:`, and deploy.sh exits 1 with
"reported no workspace image line" against a host it has already reached and already built on.

`install.sh` carries a comment above the next line saying deploy.sh parses this one, which is
why the feature list is labelled `workspace features:` rather than a second `workspace image`
line. A comment does not fail a gate. The test below does, and that is the part a comment
could never be.

**What the suite covers, and what it still does not.** Most of `tests/test-deploy.sh` drives
deploy.sh against a STUB install.sh, and the stub prints the format itself:

```bash
    printf '    workspace image: %s (%s)\n' "$image" "$source_text"
```

Those cases prove deploy.sh parses a format this test file wrote, and a stub that agrees with
its parser can never go stale. The last block of that file adds the missing half. It runs the
REAL `server/install.sh --dry-run` against the fake ssh on its PATH, parses the output with
deploy.sh's own expression, and greps `deploy.sh` for that same expression. Reindent the `echo`
in install.sh and the suite goes red, which is the failure this entry was opened for.

What is left is weaker than it looks fixed. The grep is a text search for one expression in
one file. It proves the expression is still written in deploy.sh, not that deploy.sh uses the
value that expression produces, and the two programs still agree through a line of prose
rather than through a call.

**What to build.** The verb. `install.sh --print-image` writes the resolved name alone to
stdout, deploy.sh calls that, and the prose line stays prose for a person to read. That takes
the format out from between the two programs instead of testing that both still spell it the
same way.

## Let a deployment clear a stale `DEVBOX_FEATURES`

**The gap.** `deploy.sh` now passes `--features="$FEATURES_LIST"` on every run, so a host
records what its image carries. A deployment that moves to BASE ONLY cannot clear a list
recorded earlier.

`server/install.sh`'s `resolve_workspace_features` selects on `[ -n "$FEATURES" ]`, so an
explicit empty list is indistinguishable from "not passed" and falls through to branch 2,
which keeps the host's existing value and reports it `(unchanged)`. The config then names
features the image does not carry, and no later run corrects it.

**Why it was not fixed with the rest.** The write path refuses this on purpose. Its comment
at the filter says removing `DEVBOX_FEATURES` on a run that records none "would delete an
operator's line instead of carrying it over, which is the one thing this rewrite may never
do". That invariant is correct for a run that knows nothing. It is too strong for a
`deploy.sh` run, which built the image and therefore does know.

**What to build.** Distinguish "passed" from "non-empty", rather than weakening the invariant:

- `install.sh` gains a `FEATURES_SET` flag set by both `--features` spellings, and
  `resolve_workspace_features` selects on that flag instead of on `[ -n "$FEATURES" ]`.
- An explicitly passed empty list means base only, and clears the recorded key.
- A run that passes nothing keeps carrying the operator's line over, exactly as now.
- The dry-run text and the `(unchanged)` report both need the third case.

Until then, a host that moves to base only needs its `/etc/devbox/config` edited by hand, and
`devbox-image-check` there reports against a longer list than the image was built from.

## Fix the fixture that leaks the transaction reconcile can only name

**The gap.** `devbox-runner reconcile` names a workspace Postgres backend that sits `idle in
transaction`: the role, the workspace that role belongs to, the age, the statement that left the
transaction open, and everything waiting on it. That is a diagnosis and not a repair. The LEAK is a fixture in a consuming project's test suite, in
another repository, and nothing in devbox can reach it. A project whose fixtures leak keeps
hitting this, and reconcile keeps naming it.

**Evidence it is real.** Measured three times in one day: twice on a shared host and once on
a laptop. A fixture opens a transaction and never ends it. The backend holds the
locks it took and waits for a command that never arrives. A later `TRUNCATE` in the same suite
waits on one of those locks, and Postgres cannot break the wait. The deadlock detector looks
for a CYCLE, and the holder is not itself waiting on anything, so there is no cycle to find.
The gate blocks until a person kills it.

On a laptop that stops one developer. On a shared devbox it stopped every project, because the
blocked gate held its pool grant for as long as it blocked and the pool's reaper tests
`kill -0`, which is liveness alone. A process blocked on a socket read is alive. That half is
closed: `devbox-pool` now records each grant's process start time and the moment it was taken,
`devbox-pool status` marks a grant that is stale by either measure, and
`devbox-runner reconcile` is what acts on one.

**What a project-side fix looks like.** Each of these lands in the project's repository:

- The fixture ends its transaction on every path, the failing one included. A `finally` that
  rolls back, or a context manager that owns the connection, rather than a rollback written
  after the assertions and skipped by the first exception.
- The suite proves it. A check at the end of a run asserts that no backend of the suite's own
  role is `idle in transaction`, so the next leak fails a test rather than blocking one.
- A test that truncates does not share its connection with tests that hold one open. Truncating
  needs every other session's locks released, and a session-scoped connection makes the leak's
  window the whole run rather than one test.

**Where devbox's job ends.** At the report. A workspace role is `ws_<slug>`, so a leaked
backend names the workspace, and the workspace names the checkout: the operator learns which
project on the box holds the lock. Repairing the fixture belongs to that project.

**The one devbox-side lever, and why this entry does not take it.**
`idle_in_transaction_session_timeout`, set on a workspace role, makes Postgres end the session
itself and turns a permanent block into a failed test. It also ends a transaction that is
merely long, and nothing here has measured what a legitimate long transaction costs in a
real suite. That measurement comes first, for the same reason the reconciler reports
before it reclaims: a cap set below a real workload breaks a gate that would have passed.

**What is still open.** The watchdog ends a blocker that has held a gate's lock for
`DEVBOX_LOCK_WAIT_KILL_SECONDS` (`docs/targets.md` section 8.3), and reconcile names the leak.
Both act AFTER the fact. Nothing prevents a leak, and the gate that hits one still waits out
that limit.

## Let the pool allocate memory, not only CPU

**The gap.** The pool grants ONE resource. `server/bin/devbox-pool` reads
`DEVBOX_TOTAL_TOKENS` and `DEVBOX_MAX_JOBS`, and `pool_may_grant` in `lib/devbox-lib.sh` tests
a job against exactly those two numbers. A workspace's memory comes from somewhere else
entirely: `devbox-runner` passes `--memory` to `docker run` when it creates the container, and
the size is `DEVBOX_WORKSPACE_MEMORY` from the deployment's config. Nothing compares the two.

The two numbers are also produced by different people from different evidence. A project sets
`DEVBOX_WANT_TOKENS` from a timing curve: the worker count past which its test stage stops
getting faster. A deployment sets the cap from the box's RAM
divided by the job count. Neither measurement mentions the other, and the units do not even
match: tokens come from one pool for the whole host, and the cap applies per container.

**Evidence it is real.** A gate died at its fork-heavy tail with a wall of errors and no
pytest summary, and `dmesg` held the cause:

```
Memory cgroup out of memory: Killed process <pid> (python3) constraint=CONSTRAINT_MEMCG
```

The gate forked one pytest worker per granted token, inside a container capped at 16g. The pool
granted the tokens because they were free. It had no way to ask whether that many python
processes fit in the memory the container would get.

The one place the relation IS written down is a comment above `pool_may_grant`: tokens bound
CPU, and `DEVBOX_MAX_JOBS` bounds memory, because a third job fits in tokens long before it
fits in RAM. That is the correct argument. It is also prose, so it drifted: it once named a
container cap larger than the one `devbox-runner` was creating containers with.

**What is closed.** `devbox-runner oom-count <slug>` reads the container's cgroup
`memory.events`, so the kill is readable. `devbox verify` exits 7 rather than passing a killed
gate's exit code through as a gate result. `DEVBOX_WORKSPACE_MEMORY` moves the cap out of the
source and into the deployment. `devbox doctor` prints a memory budget line, the cap divided by
`DEVBOX_WANT_TOKENS` in MB per worker, and cautions at a budget per worker as low as the one
the kill above happened at. All four report. None of them refuses.

So the joint between CPU and memory is now a warning that a developer has to run `devbox
doctor` to see. A developer who never runs it learns about the mismatch from exit 7, after the
gate has burned its minutes.

**What closing it looks like.** A project declares memory per worker beside the tokens it
wants, in `.devbox/config.env`, because that file is already where a project states what it
needs from a machine:

```sh
DEVBOX_WANT_TOKENS=10
DEVBOX_MEMORY_PER_TOKEN=512m
```

The pool then multiplies the two, compares the product against the workspace cap, and refuses
a request that cannot fit rather than granting it and letting the kernel decide. The refusal
names both numbers, the same way exit 6 names a missing requirement.

**Why that is bigger than it sounds.** The pool would allocate TWO resources, and every part of
it assumes one.

- `pool_may_grant` takes five arguments and answers one question. Two resources make it a fit
  test over a vector, and the answer stops being a comparison.
- The queue is a FIFO over one scarce thing. With two, a job that fits on memory and not on
  CPU has to either wait behind a job that fits on neither, or jump it. Both choices are
  policy, and the pool has never had to hold one.
- Memory is capped per container while tokens come from one pool for the host, so a second
  dimension is not a second column in the same table. The pool would have to know which
  workspace a grant is for, which it does not today.
- The number is harder to measure than a timing curve. Peak RSS per worker depends on the
  test that is running, not on the worker count, so a project has to measure a maximum rather
  than read a curve. A declaration set too high wastes a box that has no RAM to spare, and one
  set too low fails exactly the way this entry describes.

**What to do before any of that.** Read the doctor warning for a while. It costs nothing, and
it says whether real projects on real deployments sit near the line or far from it. A refusal
built on one incident can block a gate that would have passed.

## Check a pool capacity by one rule, on all three sides

**The gap.** Three programs check `DEVBOX_TOTAL_TOKENS` and `DEVBOX_MAX_JOBS`, and two rules
are written down. `deploy.sh`'s `capacity` class and `server/install.sh`'s `require_capacity`
accept any digit string that is not all zeros. `devbox-pool`'s `_require_positive_int` refuses
a leading zero as well, because bash arithmetic reads one as octal.

**Evidence it is real.** `016` passes both checks on the laptop. `server/install.sh` records
`DEVBOX_TOTAL_TOKENS=016` in `/etc/devbox/config`, and `devbox-pool` on that host then exits 2
on every command with `refusing '016' as this pool's total tokens`. Every gate on the box hits
that refusal. The provision does not fail over it: its verify step runs `devbox-pool status`
there and prints `devbox-pool status failed (exit 2)`, then the run carries on. The refusal
names the file, so the repair is one edit on the host.

**What to build.** Apply the strictest of the two rules on every side, so a value the pool will
not accept never reaches a host, and assert the agreement in the suite. The memory cap is the
pattern. `tests/test-workspace-memory.sh` refuses `16gb` on the deploy side and refuses it on
the install side, in one assertion per side.

Sharing the code is a larger question than making the rules agree. `deploy.sh` sources no
library, and `lib/devbox-lib.sh` is the client-server compatibility surface, where a change
that makes the two halves disagree bumps `DEVBOX_PROTOCOL_VERSION` and the release major. That is why the memory cap's two checks stayed two copies, and
the same argument applies here.

## Measure the token ask on the host that runs the gate

**The gap.** A project sets `DEVBOX_WANT_TOKENS` from a timing curve: the worker count past
which its test stage stops getting faster. A curve measured on one host is often carried to a
host with more cores, and nobody runs it again there. The ask is then inherited, not measured.

**Evidence it is real.** Two gates have reserved every token of a host while its load average
sat near a quarter of its core count, and a third job waited on the token count alone. Memory
was not the limit: a third workspace at its full cap fitted in what was free. The reservation
ran about four times the use (`docs/pool.md` section 1.1).

The critical path is the second reason an ask buys less than it reserves. A gate often has a
single-threaded stage, such as a typecheck, that takes a third of its wall time. Tokens beyond
the width of the widest parallel stage shorten nothing, and they stay reserved for the whole
gate.

**Why devbox cannot close this.** The number belongs to a project's own timing curve, and that
curve lives in the project's repository. devbox grants tokens and never runs the suite that
decides how many are worth asking for. The deployment half of the pair is in place:
`DEVBOX_TOTAL_TOKENS` reaches `devbox-pool`, so an operator can raise the total above `nproc`.
The value to raise it to rests on the same curve.

**What measuring looks like.** It happens in the project's repository, on the host the gate
actually runs on, with the rest of the host idle so the numbers mean one job:

- Time the stage that forks at several worker counts, such as 8, 16 and 32, and the host's
  core count, more than once per count. `devbox-pool run` exports the granted count as
  `PYTEST_WORKERS`, so the gate under measurement is the gate that ships.
- Take the knee of the curve, which is the first count whose next step buys only a few percent.
- Read the peak memory per worker in the same passes. `DEVBOX_WORKSPACE_MEMORY` divided by the
  worker count is the budget the kernel enforces, and a worker count too large for the cap is
  the combination that gets a gate OOM-killed.
- Set `DEVBOX_WANT_TOKENS` to the count at the knee, and `DEVBOX_MIN_TOKENS` to the smallest
  count whose wall time a developer still accepts.
- Read the host's load average while those gates run, and set `DEVBOX_TOTAL_TOKENS` from the
  ratio of reservation to load rather than from `nproc`.

Until somebody does it, both numbers are educated guesses: the ask is a measurement from
another machine, and the total is a core count standing in for a measurement nobody has taken.

## What the OOM report still cannot tell apart

`devbox verify` now reports a gate as OOM-killed when the workspace's cgroup counter grows
across the gate. The baseline is read immediately before the gate, so the interval it charges
is the gate and nothing else. Four gaps remain, and all four fail SAFE: each one under-reports
a kill rather than blaming a test failure on memory.

- **A container restart resets the counter.** `memory.events` lives in the per-container
  scope, and a restart starts it at zero. A baseline of 9 against a post-restart reading of 3
  reads as "no kill" even though three kills really happened in this run. Fix: have
  `oom-count` return the container's start time or cgroup inode beside the count, and treat a
  changed identity as "could not compare" rather than as "no kill". The server already keeps
  that third outcome apart; the client collapses it.
- **A kill outside the container is invisible.** The gate is `ssh host "devbox-pool run ...
  docker exec ..."`. Only the exec'd process joins the workspace cgroup, so a global OOM kill
  landing on devbox-pool or the docker client leaves the counter unmoved and the run reports
  an ordinary failure with no cause. Fix: on a non-zero status with an unchanged counter, say
  what was ruled out in one line, and separate ssh's own 255.
- **Exit 7 collides with a gate that exits 7.** A test runner may use any code. When the gate
  exits 7 and the counter did not move, the status passes through and a wrapper reading only
  the code cannot tell the two apart. A human can, because the OOM path prints five lines of
  stderr and this one prints none. Fix: move devbox's code out of the range a runner
  plausibly uses, or give wrappers a machine-readable marker.
- **`devbox doctor` invents the cap.** It falls back to the literal `16g` when the host records
  none, while `devbox verify` faces the same case and refuses to quote a number the laptop
  made up. The real default lives in `devbox-runner`. Fix: ask the host for the effective cap
  rather than assuming it, which puts the number under the same handshake as the rest.

**One test gap, on code that is correct.** `is_uint "$OOM_BEFORE" || OOM_BEFORE=""` guards the
case where `oom-count` exits 0 but prints a non-integer. Deleting that line leaves the suite
green, because every fixture makes the stub EXIT non-zero instead, and the downstream
empty check covers for it. Add a case where the stub exits 0 and prints a word.

## Exit 8 and exit 75 collide with a gate that returns either one

**The gap.** `devbox verify` exits 8 when it gives up waiting for pool tokens, and
`devbox-pool` exits 75 when it gives up waiting for them: on the caller's own `--max-wait`,
and on its own `DEVBOX_POOL_DEADLINE`. Both are chosen from outside the small codes a test
runner is likely to return, and neither is impossible: a project's own gate can
return 8 or 75 like any other number, and a wrapper reading only the exit code cannot tell
that run apart from a stalled queue.

**Why this is accepted rather than solved.** 75 is `EX_TEMPFAIL` from `sysexits.h`, and no
common test runner returns it. That is the same argument "What the OOM report still cannot tell
apart" above already makes for exit 7, and the same residual: a code chosen to be unlikely is
not a code that is impossible.

**What closes it.** That entry already asks for a machine-readable marker to tell exit 7 apart
from a gate that also exits 7. The same marker closes this collision too, for exit 8 and exit
75 alike: one fix, three codes.

**Strict mode.** `DEVBOX_STRICT=1` closes 7 and 8 for a caller that sets it: devbox's own
codes move to 64 to 79, an OOM kill in a gate that ran to its end keeps the gate's code, and
the event goes to stderr as `::devbox-infra::oom` or `::devbox-infra::queue`. 75 stays open in
strict mode too: the pool's 75 is read as 74 (`pool-deadline`), so a gate that exits exactly 75
also gives 74. Closing that needs the pool to say "ran nothing" outside the exit code, which is
a server change. Without `DEVBOX_STRICT` all three collisions stay as written above.
