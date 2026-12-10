# Resumable gates: a ledger of finished steps and test files

Date: 2026-11-13
Status: implemented: release 1 is 3.2.0, deployed to every target and proven on a consumer's real gate that stopped, resumed and passed (R14, see the note); release 2 (R15) is deferred by the operator
Subject: a gate the watchdog stops, or whose client dies, resumes with only the steps and test files it had not finished

Status note (2026-11-14): where the code differs from the text below, the code is what to trust.

- **The key leaves out `.git` and the worktree's `.git-common` copy** (section 3.2). `git status`
  rewrites the index on every call, so with them no two runs would share a key. The working-tree
  files the sync sends are all in it.
- **The marker carries three more fields** than section 2 names: `base` (the ledger line where
  this run began), one `open` line per unit open at the stop, and `fetched`. They make the hang
  check of section 5 step 7 exact, and let step 3 skip a second fetch.
- **Rented targets.** A gate on RunPod keeps no ledger and never resumes. A gate on a rented
  Hetzner server resumes within the same `devbox verify`, but a later `devbox verify` cannot fetch
  its ledger from a marker, because only deployed targets are fetched from.
- **The fetch has a 30 s limit**, and an older host is told apart from an oversized ledger by
  the text `unknown verb 'ledger'`, because both refuse with exit 2.
- **`devbox run --fresh` is refused with exit 2**, because a run keeps no ledger.
- **The watchdog's "Do not rerun the gate unchanged" line** still prints just before an
  automatic resume.
- **R14, the real gate (2026-11-14).** A consumer's full gate ran with a short limit and
  `DEVBOX_MAX_RESUMES=6`: three watchdog stops and three resumes, each with nearly every unit
  passed earlier, and no step or test file ran again after its `pass`. Every passed step printed
  its skip line. The gate still ended red: a few vitest files, some pytest tests and one
  strict-lint error failed. The same failures appeared at the consumer's commit before the
  ledger change, in a fresh workspace with no resume, so the consumer's own main was red. The
  resume works, and "passes" waited on a green consumer.
- **R14, a green consumer (2026-11-14).** A second consumer, whose own full gate passed, ran its
  full gate with a short limit and `DEVBOX_MAX_RESUMES=6`: two watchdog stops and two resumes,
  the passed steps skipped on the last run, only its unfinished test files run, and
  a green verdict with exit 0, in a small fraction of the full gate's time.
- **The hang line also names a step** whose own test files moved on between the two stops. One
  step of the second consumer was named once, although it advanced by hundreds of files.
  The line is a hint and changes no exit code.
- **R15 is deferred by the operator.** Asked on 2026-11-14 whether to defer release 2 until
  every consumer writes a ledger, the operator answered "Defer R15 (Recommended)". Release 2 is
  built only after all consumers have the contract.

A gate is one command to devbox: `DEVBOX_VERIFY`, run once, judged by its exit code. When the
watchdog stops it at `DEVBOX_GATE_MAX_SECONDS`, devbox exits 10 and keeps nothing. Every step
and every test file that already passed runs again on the next attempt, so a suite that ran out
of time runs out of time again.

MEASURED 2026-11-13: one project's full gate was stopped at its 3600 s limit several times in
one day. Each time its type check, lint and builds had passed, and only the test suite was
unfinished. Each rerun repeated all of it. A landing that wraps the gate in its own time limit
lost the same work when that limit killed the client.

This spec makes the gate command keep a ledger of what finished, and lets the client resume a
stopped gate from that ledger. It does not split a suite across targets.

## 1. The decision

- **D1. The ledger records a SET of finished units, not a position.** Test runners run files in
  parallel workers, so a stopped run has no single last test. A resume runs every unit the
  ledger does not record as passed.
- **D2. A unit is a step or a test file.** A step (a type check, a lint, a build) is one record.
  A test suite records one line per test file. A resume never starts inside a file: it runs the
  whole file again, with its setup.
- **D3. A ledger is valid only for the exact inputs it was written under.** Its key covers every
  synced file, `.devbox/config.env`, the values of the forwarded variables and the client
  version (section 3.2). A ledger with another key is discarded, and the gate runs in full.
- **D4. Projects plug in; nobody rewrites a test framework.** The client ships a step helper, a
  vitest reporter and a pytest plugin. A project's verify script wires them in.
- **D5. Resume is automatic, and bounded.** `devbox verify` resumes an unfinished ledger with a
  matching key by itself, at most `DEVBOX_MAX_RESUMES` times per ledger. The default is 1, and a
  project may set another value in `.devbox/config.env`.
- **D6. The ledger comes back to the laptop.** A resume can land on another target or another
  lane, so the client fetches the ledger after a stop and sends it out with the resume.
- **D7. Enforcement comes in two releases.** The first warns when a gate wrote no ledger. A
  later major refuses such a gate, once every consumer has the contract (section 7).

## 2. When a gate resumes

A ledger is **unfinished** when its gate did not return its own exit code to the client:

| How the gate ended | Unfinished | Why |
|---|---|---|
| the watchdog stopped it, exit 10 | yes | the time or the stall limit cut it short |
| the memory cap killed it, exit 7 | yes | the kill landed mid-run |
| the client died or lost its ssh session before the gate returned | yes | the gate itself never finished |
| the gate returned 0 | no | the run is complete |
| the gate returned any other code of its own | no | a failure is a result; a resume would build a green from two runs |

A gate that never started (exits 3, 4, 5, 6, 8, 9, 11, 12, 75) wrote no ledger and has nothing
to resume.

The client records each gate it starts in a local marker, `<private dir>/ledgers/<lane-1
slug>.open`, with the target, the lane slug, the run id and the key. It removes the marker when
the gate returns its own exit code. A marker that remains names an unfinished gate, whichever of
the three ways it ended.

## 3. The ledger

### 3.1 Where it lives

On the host, in the workspace's home volume, outside the synced project directory:
`/home/dev/.devbox/ledger/<project>.ledger`. `rsync --delete` of the sync never touches it, and it
survives the end of the gate. A collector that removes the home volume removes the ledger with
it, and the next gate runs in full.

On the laptop, after a fetch: `<private dir>/ledgers/<lane-1 slug>.ledger`, mode 0600.

### 3.2 The key

The client computes the key before the sync, as the sha256 of these, in this order:

1. the client version, `VERSION`;
2. the path and the content hash of every file the sync sends, from the same file list;
3. the bytes of `.devbox/config.env`;
4. each forwarded variable's name and the sha256 of its value, sorted by name. A forwarded value
   may be secret, so only its hash enters the key.

The key travels in the env header as `DEVBOX_LEDGER_KEY`. The ledger's first line repeats it.

### 3.3 The format

Plain text, one record per line, fields separated by one tab, so the tests and the client parse
it with `awk` and need no JSON tool:

```
key	<sha256>
resume	<count>
step	<name>	start
step	<name>	pass	<seconds>
step	<name>	fail	<seconds>
file	<runner>	<path relative to the project>	start
file	<runner>	<path>	pass	<seconds>
file	<runner>	<path>	fail	<seconds>
```

- A unit counts as passed only when its LAST record is `pass`. A unit whose last record is
  `fail` or `start` runs again on a resume, and one whose last record is `start` is open.
- `<runner>` is `vitest` or `pytest`, so one gate may record files of both.
- A name or a path holds no tab and no newline. A writer refuses such a unit by name.
- The writers append with one `write` per line under `O_APPEND`, so parallel workers interleave
  whole lines.

## 4. The contract a gate command implements

The host runs `DEVBOX_VERIFY` with three more variables in its environment:

| Variable | Value |
|---|---|
| `DEVBOX_LEDGER` | the ledger path of section 3.1 |
| `DEVBOX_RESUME` | `1` when this run resumes a ledger, `0` otherwise |
| `DEVBOX_LEDGER_TOOLS` | the directory that holds the three tools below |

On a fresh run the ledger is empty but for its `key` and `resume` lines. On a resume it holds the
records of the earlier runs.

### 4.1 The tools

The client ships three files in its payload, under `client/share/ledger/`:

- **`devbox-ledger`**, bash. `devbox-ledger step <name> -- <command...>` skips the step when
  `DEVBOX_RESUME=1` and the ledger records it as passed, and otherwise runs the command and
  records `start`, then `pass` or `fail`. It exits with the command's code.
- **`vitest-ledger.mjs`**, a vitest reporter and an exclusion helper. The reporter writes one
  line per test module as it starts and finishes. The helper returns the passed files, for the
  project's `test.exclude` on a resume. It supports vitest 2 and every later major a consumer
  uses. Its ledger logic is a pure module that runs under plain `node`, so the test suite proves
  it with no vitest installed.
- **`devbox_ledger.py`**, a pytest plugin loaded with `-p devbox_ledger`. It writes `start` when a
  file's first test runs and `pass` or `fail` when the file's last collected test reports, which
  holds under pytest-xdist because reports reach the controller. On a resume it deselects every
  item of a passed file at collection.

The client installs the tools in the workspace through the hooks script it already sends: the
script writes them to `DEVBOX_LEDGER_TOOLS`, `/home/dev/.devbox/ledger-tools/`, before
`devbox_verify` runs. The tools are therefore the version of the client that judges the gate, and a
project needs no extra dependency in its workspace. With `DEVBOX_QUEUE_FULL_ACTION=local`,
`DEVBOX_LEDGER_TOOLS` names the client's own `client/share/ledger/` and the ledger sits in the
private dir.

### 4.2 What a project changes

Each consumer's verify script, once:

```bash
"$DEVBOX_LEDGER_TOOLS/devbox-ledger" step typecheck -- npm run typecheck
"$DEVBOX_LEDGER_TOOLS/devbox-ledger" step lint -- npm run lint
npx vitest run
PYTHONPATH="$DEVBOX_LEDGER_TOOLS" pytest -p devbox_ledger
```

and, in its vitest config, the reporter and the exclusion together:

```js
const ledger = process.env.DEVBOX_LEDGER_TOOLS ? await import(`${process.env.DEVBOX_LEDGER_TOOLS}/vitest-ledger.mjs`) : null;
test: { exclude: [...configDefaults.exclude, ...(ledger ? ledger.passedFiles() : [])], reporters: ['default', ...(ledger ? [new ledger.default()] : [])] }
```

The config form and not `--reporter=<path>`: MEASURED 2026-11-13, vitest 3.2 refuses at startup
a reporter file outside the project folder ("Failed to load custom Reporter"), and the tools
directory is outside it. vitest 2, 4 and 5 accepted the flag, and all four took the config
form. A browser suite, such as Playwright, runs as one step: it resumes as a whole, never per
file.

## 5. The resume, on the laptop

1. `devbox verify` computes the key (section 3.2).
2. It looks for an unfinished gate of this worktree: the `.open` marker of section 2.
3. With a marker whose key equals this key, it fetches the ledger from the marker's target and
   lane with the `ledger` verb (section 6), unless the local copy is already as new. A fetch that
   fails (the target is gone, the volume was collected, an older host refuses the verb) prints
   one line and runs the gate in full.
4. When the ledger's `resume` count is below `DEVBOX_MAX_RESUMES`, the run is a resume: it joins
   targets as any run does, and the hooks script writes the ledger back into the workspace that
   granted it, with `resume` one higher. Otherwise the client discards the ledger, says why, and
   runs the gate in full.
5. A marker with another key is stale: the client discards it and its ledger, and runs in full.
6. After a stop (exit 10 or 7), the client fetches the ledger at once. When the count allows
   another resume, it starts one in the same `devbox verify`, so a landing needs no second call.
   Each resume has its own `DEVBOX_GATE_MAX_SECONDS`.
7. A file that is open (`start` with no later line) at two stops in a row is named in the
   message: `devbox verify: <path> was running at both stops; it may hang`.

`devbox verify --fresh` ignores any ledger and runs the gate in full. `DEVBOX_MAX_RESUMES=0`
turns resuming off for a project; the gate still writes its ledger.

Each resume prints one line before its gate: `devbox: resuming, <n> of <total> units passed
earlier, resume <count> of <max>`.

## 6. The host half: the `ledger` verb

`ledger <slug> <project>` prints the workspace's ledger file on stdout and exits 0, or exits 1
with one line when there is none. It is read-only, as `dev` inside the container, with a size
cap of 4 MiB, past which it refuses with exit 2. It is a new verb in BOTH `devbox-gate` and
`gate-root`, each word checked by the existing guards, with cases in
`tests/test-gate-dispatch.sh`.

Writing the ledger back needs no verb: the hooks script already reaches the workspace bash on
stdin, and the client controls every byte of it. That is the same trust boundary as today,
because `DEVBOX_VERIFY` itself is client-supplied code that runs in the workspace.

## 7. Enforcement and the version effect

**Release 1, a minor (3.2.0).** The verb, the tools, the key, the markers and the automatic
resume. A new verb keeps the protocol (`AGENTS.md`), so `DEVBOX_PROTOCOL_VERSION` stays 3 and no
consumer must bump. The hosts need a deploy before a resume can fetch; until then step 3 of
section 5 runs the gate in full and says why. A gate that wrote no `step` and no `file` record
gets one warning line after its result: `devbox verify: this gate wrote no ledger, so a stop
cannot resume it`. Its exit code is unchanged.

**Release 2, a major (4.0.0, protocol 4).** Once every consumer's verify script writes a ledger,
a verify gate that returns 0 with no `step` and no `file` record exits 13: `the gate passed but
wrote no ledger`. This makes a consumer change its gate, so by the release rule it moves the
protocol and the major, and every consumer bumps its pin with the redeploy. `devbox run --
<command>` is not a gate and is never refused for a missing ledger.

New exit code, for `README.md` "Exit codes": **13**, release 2 only, a verify gate that passed and
recorded nothing. It is devbox's own and is not a test result.

## 8. What this does not do

- No splitting of a suite across targets or lanes. The operator rejected it for this change.
- No resume inside a test file, and no resume of a single test.
- No resume after a completed run, failed or passed (section 2).
- No retry of a failed file within one run.

## 9. Risks

- **A green from two runs.** Order-dependent bugs and flaky tests can pass on the second run. The
  key of D3, the default of one resume and the rule that a failure is never resumed bound this.
  A project that wants every landing from one clean run sets `DEVBOX_MAX_RESUMES=0`.
- **A plug-in that records `pass` too early** would skip a file that never finished. The tests in
  section 10 drive each writer through a stop mid-file and assert the file runs again.
- **Two limits of wall clock.** With the default, a gate that is stopped twice took two
  `DEVBOX_GATE_MAX_SECONDS`. The second run holds only the unfinished units, so it is shorter.

## 10. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| D1 | a resume runs every unit the ledger does not record as passed, and no passed one | a test writes a ledger with passed, failed and open units, resumes, and finds only the failed and open ones run | merged |
| D2 | a test file is the smallest unit a resume skips, and a step is one unit | the vitest and pytest writer tests stop a run mid-file and find the whole file run again | merged |
| D3 | a ledger whose key differs from the current one is discarded and the gate runs in full | a test changes one synced byte, then the config, then a forwarded value, and each time finds a full run | merged |
| D4 | the client payload carries the step helper, the vitest reporter and the pytest plugin, and both packages ship them | `client/share/ledger/` holds the three files, and the npm and wheel payload tests list them | released |
| D5 | `devbox verify` resumes an unfinished matching ledger by itself, at most `DEVBOX_MAX_RESUMES` times, default 1 | a test stops a fake gate twice and finds one resume, then a full run; with the key set to 0, none | merged |
| D6 | after a stop the client fetches the ledger, and a resume on another target or lane carries it there | a test grants the resume on a second fake target and finds the ledger written into that workspace | merged |
| D7 | release 1 warns when a verify gate writes no ledger and leaves its exit code alone | a test runs a gate with no records and finds the warning line and the gate's own code | released |
| R1 | a gate whose client died is resumed by the next `devbox verify` of that worktree | a test kills the client mid-gate, runs verify again, and finds a resume from the marker | merged |
| R2 | a file open at two stops in a row is named as a possible hang | a test stops twice with the same open file and finds the line naming it | merged |
| R3 | `devbox verify --fresh` ignores every ledger | a test with a valid unfinished ledger and `--fresh` finds a full run | merged |
| R4 | `DEVBOX_MAX_RESUMES` outside 0 to 9 stops the run with exit 2 before anything reaches a host | a test sets 10 and finds exit 2 and no ssh call | merged |
| R5 | the `ledger` verb prints the workspace ledger read-only, refuses a bad word in both programs, and refuses a ledger over 4 MiB | cases in `tests/test-gate-dispatch.sh` and a runner test with a 5 MiB file | merged |
| R6 | a host without the `ledger` verb makes the client run the gate in full with one line that says why | a test fakes an older host's refusal and finds the line and a full run | merged |
| R7 | a forwarded value enters the key only as a hash | a test greps the key inputs and the ledger for a forwarded value and finds none | merged |
| R8 | the protocol stays 3 and the release is a minor | `DEVBOX_PROTOCOL_VERSION` equals the last tag's, and `VERSION` is 3.2.0 | released |
| R9 | `README.md` "The project's config.env" names `DEVBOX_MAX_RESUMES`, and a new section states the ledger contract, the tools and the resume rules | read the sections | released |
| R10 | `packaging/client/README.md` states the same contract for the client distribution | read the section | released |
| R11 | the `AGENTS.md` layout table names `client/share/ledger/` and the `ledger` verb in both gate programs | read the table | merged |
| R12 | the new test files run in the client tree that `tools/export-client.sh` writes | the exported tree's `tests/run-tests.sh` runs them, with assertions | released |
| R13 | the hosts run the `ledger` verb | `devbox doctor` from a consumer passes, and a stopped gate resumes on a deployed target | deployed |
| R14 | one consumer's real gate resumes after a stop with only its unfinished files | a real gate stopped at a short `DEVBOX_GATE_MAX_SECONDS` resumes and passes | proven |
| R15 | release 2 refuses with exit 13 a verify gate that passed and recorded nothing, and bumps the protocol to 4 | a test, the README exit code row, and `DEVBOX_PROTOCOL_VERSION` | released |
