# The client learns what each test and step reads, so a project writes facts only

Date: 2026-11-14
Status: draft
Subject: the client selects tests and carries steps from the files they really read, sizes workers from the grant, starts declared services, and gives a landing tool and CI what they need, so no consumer keeps gate logic of its own

Status note: where the code on `spec/learned-selection` differs from this text, read from the
code on 2026-11-15. Section 5.6 states the interfaces as built.

- **Wider: a runner step traces on every run that runs it**, with or without `inputs=`. For a
  runner step, `inputs=` sets only the key, and its test files are still selected by their
  trace. `inputs=` turns the trace off for a step without a runner alone (D4).
- **Narrower: `rerun=always` does not trace again.** A step without a runner traces again on
  `DEVBOX_RERUN=full`, `--full` and `--fresh`, not on `rerun=always` (section 6).
- **Wider: more runs fall back to every test file.** Besides a missing map (D3), a runner step
  runs in full when its map was traced under another base (client, config, step line,
  forwarded values) or another setup key while it read under a setup output, and when its
  newest result failed with a code other than 1 or left a file open.
- **Wider: the test files of a runner step** come from the runner's name rule over the manifest
  (`test_*.py`, `*_test.py`; `*.test.*` and `*.spec.*` with a script extension) under its
  `dir=`, plus its map. A new test file goes to the step of its runner whose known files share
  the deepest folder with it, so one app's new test never reaches another app's runner.
- **Narrower: only a complete gate writes a map** (section 5.5 says every gate that ran the
  step).
- **Wider: `devbox probe` takes `--local`**, runs every file in one `devbox run` from one fixed
  worktree, `<git common dir>/devbox/probe`, under a lock, exits 0 when the newest record has no
  failed step, and exits 1 when there is no record.
- **Wider: `devbox run` starts the declared services** before its command.
- **Section 8 on `--local`:** the postgres container gives each run a database with no role of
  its own, the rabbitmq container a vhost, and redis and minio run one container per run.
  The containers match a host's workspace: postgres has `max_connections=300` and the
  `postgresql+psycopg://` scheme, and rabbitmq takes the fixed ports 5672 and 15672 when both
  are free, because suites that make a vhost per worker call the management API there.
- **Section 7:** the workspace memory is `memory.max`, else `memory.high`, else the machine's
  `MemTotal`. With no `DEVBOX_TOKENS`, on a laptop and in CI, `nproc` is the grant.
- **D10:** the shard split weighs each file by the newest record's seconds, and a file no
  record timed by the mean of the timed ones. A shard carries or selects inside its part as the
  whole step would.
- **D10, wider:** `--shard 1/1` of a step with no runner runs that whole step, because the
  matrix gives such a step that one entry and CI passes it as it stands.
- **D5, wider:** a vitest 2 or 3 step also gets `--minWorkers=1`, because vitest 2 refused a
  `--maxWorkers` below its minimum from the cores.
- **D4, narrower, 3.4.1: a listed directory keys by the names of its own entries.** The key
  held every synced file under it, with its content: a lint and a format check that listed
  `docs/` ran again on a one-line Markdown edit, and a type check that listed the root never
  carried. D4 now says what the code does.
- **Section 7, narrower, 3.4.1: at most `DEVBOX_TOKENS` runner steps run at once.** Each gets at
  least one worker, and every runner step of a monorepo once started together and ran several
  times as many test processes as the grant had tokens. A step without a runner never waits.
- **Section 9, narrower, 3.4.1: the record gives a ledger file to its own step.** The ledger
  names a runner, not a step. With several steps of that runner, the file goes to the steps
  whose plan names it, else whose `dir=` is the longest prefix of its path (no `dir=` is the
  shortest), then, among a tie, to those whose `inputs=` holds it. A file under no candidate's
  folder goes to none. A fallback once gave a file to every step of its runner.
- **Section 6, narrower, 3.4.1: a runner step plans only its own test files.** Every `file`
  and `test` path lies under its `dir=` and passes its runner's name rule or is in its own map.
  A failed file of another step's folder never counts, so a step whose recorded failed files
  all lie elsewhere runs in full.

**P3, MEASURED 2026-11-14.** `strace -f` runs in a Sysbox devbox workspace and in a container
with docker's default seccomp profile, and it costs far more than the 10 % bound of section 13
on a type check and a lint. The workspace image had no `strace`; installed with `apt-get`, it
attached. On a synced monorepo, read-only, with `-f -qq -e trace=%file`, a type check ran about
2.5 times as long as untraced and a lint about 5 times as long. `--seccomp-bpf` cut that, and
the runner's own form, `-f -qq -y --seccomp-bpf -e trace=%file,getdents64,?getdents,fchdir,clone,?clone3,?fork,?vfork`,
still added more than half to the type check and from double to several times to the lint. The
runner traced and parsed that lint into one transport chunk. Under every form a traced `sudo`
fails ("effective uid is not 0", and with seccomp-bpf "no new privileges"), so the runner runs
such a step again untraced. Two sections change: 5.3's command becomes the runner's form above,
and by section 13's rule a type check and a lint trace only when the plan asks (`trace 1`),
never on every run.

**P3 on a CI runner, MEASURED 2026-11-15** on a GitHub-hosted `ubuntu-26.04` runner, the image
`.github/workflows/verify.yml` runs on, with strace from the image's packages. It attached under
every form, with no setup but the package. Wall clock, three runs each:

| Workload | Untraced | `-f -qq -e trace=%file` | the runner's set, `-y`, no seccomp-bpf | the runner's set, `--seccomp-bpf` |
|---|---|---|---|---|
| `shellcheck -x` over this repository's shell files | 46.4 to 47.5 s | 48.9 to 50.2 s, 3,213 lines | 50.0 to 51.5 s, 3,216 lines | 44.9 to 47.1 s |
| `tsc --noEmit` of TypeScript's own `typescript.d.ts` | 1.1 to 1.3 s | 1.5 to 1.6 s, 251 lines | 1.5 s, 257 lines | 1.2 to 1.3 s |

With seccomp-bpf the runner's form costs nothing a run can measure on these two workloads, and
under 10 % without it. These workloads make few file calls per second of CPU, unlike the lint
above, so the cost of a file-heavy step on a runner stays the workspace's figure. A traced
`sudo -n true` exits 1 on the runner too, plain and with seccomp-bpf, so a CI step that runs
`sudo` runs again untraced there as well. The proxy of the first measurement, ubuntu under
docker on a laptop, read the same shape.

**P2, MEASURED 2026-11-14 and 2026-11-15 on a devbox workspace through `devbox run`, vitest 2,
3 and 4.** The `NODE_OPTIONS=--import` hook of section 5.2 reaches every vitest worker in the
forks and the threads pools. A fixture in `/tmp` of the workspace had two test files that
import one helper, and the helper reads a data file when it loads. In both pools, with isolate on
and with `--no-isolate --no-file-parallelism`, both test files listed the data file. A third file
that lists a directory and runs `execSync` got its `list` line and `partial <file> child_process`,
and a fourth file got neither. With isolate off, the trace of the worker alone gives the data
file to the first test file only, because the second file takes the helper from the module
cache. The reporter closes that gap: the hook also writes each read whose innermost repository
frame is a helper module to a `vitest-<pid>[-<thread>].modules` file, and the reporter gives that
read to every test file whose module graph holds the helper. Section 5.6 gains that side file,
which only the reporter reads, so the runner collects `*.trace` alone. Most of a vitest trace is
the module graph, over a hundred `read` lines per test file, and the reads of the
workers add a line or two per file. The cost is below what a shared host's noise lets a run
measure: alternated pairs on a suite of a few hundred files gave differences of a few percent
either way. A flaky file that uses fake timers failed once traced and once untraced, then passed
five runs each way, so neither failure is the trace's.

**P1, MEASURED 2026-11-15** on a devbox workspace with pytest and pytest-xdist, with the plugin
of section 5.1 as built: an audit hook for `open`, `os.listdir`, `os.scandir`, `exec` and the
child-process events, a wrapper of `builtins.__import__` and `importlib.import_module` that
records the edge importer to imported on every execution, and a node of its own for each
session or package fixture. The fixture, in `/tmp` of the workspace: `helper.py` reads
`data/table.txt` when it is imported, a session fixture reads `data/shared.txt`, and `test_a.py`
and `test_b.py` import the helper and use the fixture. Under `-n 2 --dist loadfile` the two files
ran in workers `gw0` and `gw1`. Under `-n 1` both ran in `gw0`. With no xdist both ran in one
process. In all three runs both files list both data files, so a module-cache hit and a
fixture-cache hit keep their reads. The cost, on a small suite in one process, alternating
pairs: inside the host's noise, with user CPU a few percent more. On a suite of some hundred
test files under `-n 4 --dist loadfile`, one pair: under 10 % more wall clock and CPU. Both
stay under the 10 % of section 13. On a busy shared host two untraced runs of one suite differed by
more than half, so one pair on a busy host proves nothing.

**P1 finding: the partial mark of section 5.4 marked every test file of that suite.** A
session fixture called a library that runs
`git rev-parse HEAD`. The fixture's node is partial, and every test file reaches it. Under
section 5.4 as written, such a suite selects every test file whenever a step input changes, so
D2 gives it nothing. The plugin names the program in the reason, as in
`child process (subprocess.Popen git)`, so a rule can tell a child that reads no repository file
from one that does. Section 5.4 now holds that rule.

**P4, MEASURED 2026-11-15** from the traced run of that suite. Each test file records the
closure of everything it imports, so most of the size is the same module paths repeated per test
file. The map of section 5.5 grows linearly with the test file count, and the gzipped transport
is several times smaller than the raw trace. A suite of a few thousand test files gives a map of
megabytes, not gigabytes. A trace that carried each node's own reads and the import edges once,
with the client computing the closures, would be a fraction of that. Section 5.6 keeps the
expanded form until the operator decides.

This spec continues `docs/specs/2026-11-14-client-owns-the-gate-design.md`. That spec moved each
consumer's wrapper into the client. It left one rule with the project: a project writes the
`inputs=` of each step, and the client trusts them. This spec removes that rule and the logic
that every consumer then had to write again around it.

## 1. Why

A read of projects that moved to the 3.3 client found two facts.

**The move lost change selection everywhere.** A step without `inputs=` hashes every synced file,
so any change, a Markdown edit included, runs it in full. A project's test step has no
`inputs=` or too few, because no project can write the list. Its tests read files they do not
import: documentation, fixtures, configs, generated files. MEASURED 2026-11-14: a docs-only
change that the deleted wrappers answered with a few guard files in seconds now runs the whole
suite, many minutes.

**Projects still carry gate logic, in copies:**

| Logic still in projects | What the client lacks |
|---|---|
| `inputs=` lists copied by hand from a monorepo tool's graph, tables of files a suite reads, an import-graph script per project | the client does not know what a test or a step reads |
| worker-count formulas from cores, memory and `DEVBOX_TOKENS`, a CPU pin, a worker variable nothing reads | a container shows every host core, and the client exports no worker count a runner obeys |
| `after=` used only so that two suites do not fight for the grant | parallel steps do not share the grant |
| a `cd` into a subfolder that rewrites failed-file paths, or a step that gave up `runner=` | no step runs in a subfolder |
| a resume exclusion wired into each vitest config | a resume passes `--exclude`, which a vitest 2 release ignores in a project that sets its own `exclude` |
| a landing script that parses the `devbox: red (...)` text and builds its own probe of main | no machine-readable list of failed steps, and no probe |
| a script that installs and waits for a broker or an object store, a `services` step, a refusal of laptop gates | Postgres is the only service a project can declare |
| CI that writes the step list again, with path filters and shard tables, and no client | no CI matrix and no file-level shard from `.devbox/steps` |

Each row is one rule that every project wrote for itself. `.claude/rules/simplicity-first.md`
says two copies is the trigger to refactor.

## 2. The decision

- **D1. The runner plug-ins record what each test file read.** The pytest plugin and the vitest
  reporter already run beside every test file to write the ledger. They also record, per test
  file, every repository file it opened, listed or imported, and every file that any module it
  imports opened, listed or imported. A module imported once and then served from the module cache
  still counts for every test file that imports it (section 5.1).
- **D2. A runner step runs only the test files that can see the change.** Under
  `DEVBOX_RERUN=changed`, a `runner=` step selects a test file when the file is new or changed,
  failed in its last result, has no recorded reads, or read a file whose content changed since its
  last pass. A directory it listed counts as read, so a file added to it selects it. The client
  passes the selected files to the runner itself. This is the default, with no attribute. It
  replaces `select=related`, the consumers' import-graph scripts and every `inputs=` on a test step.
- **D3. Zero selected is a pass only when the trace proves it.** A change that no recorded read
  reaches selects nothing, and the step is recorded `carried` with the reason
  `no test read a changed file`. A test file whose trace is partial (section 5.4) is selected
  whenever any input of its step changed. A step whose map is missing runs in full. The client
  never calls `vitest related`, so its "No test files found" exit 0 cannot reach a record.
- **D4. Every step learns its inputs.** A step without `inputs=` is traced with `strace -f` when it
  has no trace yet, when its step line, the config or the client version changed since its trace,
  and on `--full`. The trace format replaced the client version there
  (`docs/specs/2026-11-16-gate-overload-design.md`, D11). Between traces it runs untraced, because the trace costs more than most changes
  save (P3). Its key hashes the content of the files the trace read, the names of the synced
  entries directly in each directory the trace listed (so a file added to or removed from a
  listed folder changes the key, and an edit to a file it only listed does not), the setup key
  when a read fell under a setup output (`node_modules/`, `.venv/`), and the step line, the config,
  the forwarded environment and the client version, as today. A step with no trace yet hashes every
  synced file, as today. `inputs=` stays as a manual override that turns the trace off for that
  step.
- **D5. Workers come from the grant.** For a `runner=` step the client appends the runner's own
  worker option, unless the command already sets one: `--maxWorkers=<n>` for vitest and
  `-n <n>` for pytest when pytest-xdist is installed. `<n>` is the step's share of the grant,
  capped by the workspace memory and by the number of selected files (section 7). Every step gets
  `DEVBOX_WORKERS=<n>` in its environment. Steps that run at the same time split the grant, so no
  `after=` is needed only to stop two suites fighting.
- **D6. A step may run in a subfolder.** `dir=<path>/` runs the command there. The client maps
  every file path it passes or reads between that folder and the repository root: the selected
  files, the failed files, the ledger and the reporter path.
- **D7. A resume and a selection pass the files to run.** The client never passes `--exclude`.
  A resumed or selected step gets the list of files still to run, so a project's own `exclude`
  cannot hide the client's choice, and no project config wires a ledger helper.
- **D8. A project declares its services.** `DEVBOX_SERVICES` names `postgres`, `redis`,
  `rabbitmq` and `minio`. The client starts or reaches each one on every gate, waits until it
  answers, gives each run its own database, vhost or bucket, and exports each URL under the name
  the project chooses. A service is never a step, so a carried plan cannot leave it stopped.
- **D9. The result is machine-readable, and main can be probed.** `devbox result --failed-steps`
  prints the failed steps. `devbox probe <rev>` runs the failed test files of the newest record at
  another revision and prints one line per file. A landing tool reads these and parses no text.
- **D10. CI runs the same steps file.** `devbox ci matrix` prints the GitHub matrix of steps and
  file shards from `.devbox/steps`. `devbox verify --local --step <name> --shard <i>/<n>` runs one
  shard, balanced by the durations of the ledger. On CI and on a laptop `--local` starts the
  declared services in docker.
- **D11. The client schedules nothing.** No timer, no age rule and no forced full run. A full run
  happens when someone asks for it: `devbox verify --full`, or a CI job that runs every step. That
  full run also refreshes every trace.
- **D12. Landing is not the client's.** The landing tool merges, pushes and proves. The client
  gives it the exit code, `devbox result --failed-steps`, `devbox result --failed-files` and
  `devbox probe`.

## 3. The interface

New or changed:

| Command | What it does |
|---|---|
| `devbox verify` | as in 3.3, with D2 to D8 applied under `changed` |
| `devbox verify --plan` | also prints, per runner step, the selected files and the reason for each (`changed`, `failed`, `new`, `read <path>`, `no trace`) |
| `devbox verify --step <name> --shard <i>/<n>` | run shard `i` of `n` of one runner step: its test files split by the ledger's durations, by path when no duration is known. The record is partial |
| `devbox result --failed-steps` | the failed steps of the newest record, one per line |
| `devbox result --json` | the newest record as one JSON object: the steps with outcome, seconds, code and failed files |
| `devbox probe <rev>` | check out `<rev>` in a temporary worktree, run each failed test file of the newest record with its step's command, print `probe <step> <path> pass|fail`, remove the worktree. Exit 0 when every file ran, 1 when one could not run |
| `devbox ci matrix` | print `{"include":[{"step":...,"shard":"1/4"},...]}` from `.devbox/steps`, one entry per step and shard |

The exit codes of `README.md` stay. `devbox probe` refuses an unknown revision with exit 2.
`devbox ci matrix` refuses a broken steps file with exit 2, as `verify` does.

## 4. What a project defines

### 4.1 `.devbox/config.env`

New keys:

| Key | Default | Meaning |
|---|---|---|
| `DEVBOX_SERVICES` | empty | the services of D8, separated by spaces: `postgres redis rabbitmq minio` |
| `DEVBOX_SERVICE_ENV` | the names in section 8 | `<service>=<VARIABLE>` pairs: the variable each service's URL is exported under |
| `DEVBOX_WORKER_MEMORY` | `1536M` | the memory one test worker needs, for the cap of section 7 |

`DEVBOX_NEEDS_POSTGRES=1` reads as `DEVBOX_SERVICES` holding `postgres`, and
`DEVBOX_DB_URL_VAR` as its `DEVBOX_SERVICE_ENV` name, until release 2.

### 4.2 `.devbox/steps`

New attributes:

| Attribute | Default | Meaning |
|---|---|---|
| `dir` | the repository root | a folder ending in `/`: the command runs there (D6) |
| `shards` | 1 | the number of CI shards `devbox ci matrix` gives a runner step |
| `requires` | none | `DEVBOX_REQUIRES` tokens this step alone needs. A run asks a target for the tokens of the steps it will run |

Changed:

| Attribute | Before | Now |
|---|---|---|
| `inputs` | the files a step reads; every synced file when absent | an override: it turns the trace of D4 off for that step. Absent, the step learns its inputs |
| `select=related` | `vitest related` on the changed files | accepted with one warning line and ignored, because D2 selects for every runner step. Release 2 refuses it |

An example steps file after this spec:

```
# .devbox/steps
typecheck                                    -- npx tsc -b --noEmit
lint                                         -- npx eslint .
test         runner=vitest narrow=failed shards=4 -- npx vitest run
service      runner=pytest narrow=failed dir=service/ -- uv run pytest
build                                        -- npm run build
```

No `inputs=`, no worker count, no `cd`, no CPU pin and no `after=` for CPU.

### 4.3 What leaves each consumer

| Leaves | Replaced by |
|---|---|
| every `inputs=` on a step, and `DEVBOX_SHARED_INPUTS` copied from a monorepo tool | D4, and D1 for test files |
| tables of files a suite reads, import-graph scripts, `select=related` | D1, D2 |
| worker formulas in vitest configs, Makefiles and env scripts, CPU pins | D5 |
| `after=` that only serialises CPU | D5 |
| `cd <folder>` in a step and the rewrite of failed-file paths | D6 |
| a resume helper in each vitest config | D7 |
| broker and object-store install scripts, their readiness polls, a `services` step | D8 |
| a landing script's text parse and its own probe of main | D9, D12 |
| CI step lists, path filters and shard tables | D10 |

A consumer keeps: `.devbox/config.env`, `.devbox/steps`, `.devbox/exclude`, its test helpers
that run inside a step, its opt-in test tiers, and the landing tool of its operator.

## 5. How the client learns what was read

### 5.1 A pytest test file

The `devbox_ledger` plugin adds, when the plan asks for traces:

- `sys.addaudithook` for `open`, `os.listdir`, `os.scandir` and `os.walk`. Each event with a path
  inside the repository is added to the current owner: the module being imported, or the test file
  being collected or run.
- An import tracker that sees every import statement, cache hits included, and records the edge
  importer to imported module. A module's own reads belong to the module. A test file's reads are
  its own reads, plus the reads of every module in its import closure.
- An event whose path is outside the repository is dropped, except under `.venv/`, which marks the
  setup key as read.

This closes the trap of a shared module cache: with xdist `--dist loadfile`, a worker imports a
helper for the first test file only, and a tracer that saw only file opens would give the helper to
that one file.

### 5.2 A vitest test file

A hook that the client loads into every vitest worker, through `NODE_OPTIONS=--import`, wraps the
`fs` read, stat and directory functions and writes each repository path to a per-worker file, owned
by the test file that worker is running. The reporter adds, per test file, the module graph vitest
already holds. A run with `isolate: false` shares modules between files, so the module graph, not
the first import, decides what a file imports.

### 5.3 A step command

The runner starts a traced step (D4 says when) as `strace -f -qq -y --seccomp-bpf` with the file,
listing and process calls, writing to a log. The client keeps each path inside the repository that
the command opened for reading, listed or stat-ed, and drops `.git/`. A path that is not in the sync
manifest, such as a tool's own ignored cache, never enters a key. A
path under a setup output marks the setup key as read. When `strace` is missing or cannot attach,
the step runs untraced, keeps its earlier inputs or every synced file, and `--plan` says
`no trace: <reason>`.

### 5.4 What a trace cannot see, and the partial mark

A test file or step is marked partial when, during its run:

- it started a child process that is not the runner's own worker (a `subprocess`, a `child_process`,
  an `os.system`) and that may read repository files, because the child's reads are outside the
  in-process trace;
- its trace file was cut short.

A vitest test's `worker_threads` Worker, and a `node` child it starts directly, are not
partial when the hook in them confirms that it loaded and recorded their reads for the test
file (section 5.7). A Worker or child that a later test file may reach is partial for that
file.

A child process reads no repository file, and marks nothing partial, when all three hold:

- its program resolves to a path outside the repository;
- no argument, split on white space, names a path that exists inside the repository, relative to
  the child's working directory or to the repository root;
- no word of its command, by base name, is an interpreter or a build tool, which reads the working
  directory without naming it, so `/usr/bin/env python3`, `nice` and `timeout` in front of one
  count too: `python*`, `node`, `deno`, `bun`, `ruby`, `perl`, `php`, `java`, `sh`, `bash`, `dash`,
  `zsh`, `make`, `npm`, `npx`, `pnpm`, `yarn`, `uv`, `poetry`, `cargo`, `go`.

MEASURED 2026-11-15 (P1): a session fixture whose error-reporting library runs `git rev-parse
HEAD` marked every test file of a real suite partial, so selection gave that suite nothing. By the
rule above `git rev-parse HEAD` reads no repository file: `.git/` is outside every key. A read
owned by `-` in a runner step's trace, made outside any test file, counts for every test file of
that step.

A partial test file is selected whenever any file its step read changed. Network and database
reads do not mark a file partial: a test builds its own data, from files its trace records.
Environment variables are in the step key already.

### 5.5 The map

One map per step, `<git common dir>/devbox/maps/<step>.map`, plain text, written by rename after
each gate that ran the step:

```
path      <id>  <repository path>
dir       <id>  <repository path>/
file      <test file>  <run-id of its last pass or ->  partial|complete  <id>,<id>,...
step      <run-id of the step's last full trace>  partial|complete  <id>,<id>,...
```

A test file that ran replaces its own line. A test file that is gone loses its line. The run id
points at the record whose manifest (`<run-id>.files`) gives the hashes of that pass. A record that
was pruned makes its files `no trace`, so they run. A map that cannot be read runs the step in
full, with one warning line.

One map per step and context, `<step>.<ctx>.map`, replaced the one map per step, and the client
version left the map's context and the trace base: `docs/specs/2026-11-16-gate-overload-design.md`,
section 6 (D8 to D11).

### 5.6 The contracts between the parts

Each part is built and tested alone, so these interfaces are fixed here. The text below is the
interface as built and merged on `spec/learned-selection`.

**The plan file** (`devbox-plan` writes it, `devbox-steps` reads it). The 3.3 step line gains
three fields, and two line kinds are new. Fields are separated by one tab:

```
step   <name>  run|carry|narrow|select  <key>  <runner or ->  <after, comma-separated, or ->  <base64 command>  <dir or ->  <trace 0|1>
file   <name>  <repository path>      a file the runner runs: narrowed, selected or resumed
test   <name>  <repository path>      every test file of a runner step, in path order
```

`select` replaces `related`. A `narrow` or `select` step runs exactly its `file` lines. A `run`
step of a runner on a resume runs its `test` lines less the files whose last ledger record is
`pass`, passed as file arguments (D7). `trace 1` asks the runner for a trace of that step.

- A `file` line appears only under a `narrow` or `select` step, and the runner refuses one under
  any other plan. A `narrow` or `select` step with no `file` line is refused too.
- `test` lines appear only for a runner step that does not carry.
- With `dir`, every `file` and `test` path lies under it, and the runner refuses one outside.
- `trace 1` is set on every runner step that runs. A step without a runner and without
  `inputs=` gets it when its map holds no valid trace of it, when the hash of the client
  version, the config and the step line differs from the one its trace was taken under, and on
  `DEVBOX_RERUN=full`.

**The trace files** (the runner plug-ins and the runner write them). The runner sets
`DEVBOX_TRACE_DIR=<logs>/trace/<step>` and `DEVBOX_TRACE_ROOT=<project directory>` for a step
with `trace 1`. Each process writes `$DEVBOX_TRACE_DIR/<kind>-<pid>.trace`, tab-separated, every
path relative to the repository root:

```
read     <test file or ->  <path>         a file opened or stat-ed, or a module imported
list     <test file or ->  <path>/        a directory listed
setup    <test file or ->                 a read under node_modules/ or .venv/
partial  <test file or ->  <reason>       a child process, or a trace cut short
partial  <test file>  <reason>  <token>  a Worker or node child given the test file (5.7)
covered  <test file>  <token>            that Worker or child loaded the hook (5.7)
```

The runner removes each tokened `partial` line that a `covered` line confirms, and every
`covered` line, before it packs the trace (section 5.7), so the client never reads either
tokened form.

`-` is the step itself: a non-runner step's `strace` trace. A runner step's own inputs are the
union of its test files' reads and its test files.

- The files are `strace-<pid>.trace` from the runner for a step without a runner,
  `vitest-<pid>.trace` from the reporter and from a forks-pool worker, and
  `vitest-<pid>-<threadId>.trace` from a threads-pool worker. The hook also writes
  `vitest-<pid>[-<threadId>].modules`, lines `<kind>\t<module>\t<path>` for each read whose
  innermost repository frame is a module other than the test file. Only the reporter reads
  that side file, and the runner collects `*.trace` alone.
- The root directory is `list - ./`.
- A `read` of a path that is a directory when the trace is parsed is a stat, and the runner
  drops it. A listing of that directory is its own `list` line.
- The partial reasons are `child_process`, `worker_threads` and `shared worker` from the vitest hook, `a path
  holds a tab or a newline` from the hook and the runner, and `trace cut short` from the runner
  for an strace log that is missing or ends without a newline. The client adds `the trace
  arrived incomplete`, `the runner sent no trace of this step`, and the reason of an `untraced`
  line.
- The runner's strace form is `strace -f -qq -y --seccomp-bpf -e
  trace=%file,getdents64,?getdents,fchdir,clone,?clone3,?fork,?vfork -o <log>`. A probe of
  `strace ... true` decides it once per gate: without `--seccomp-bpf` when the kernel or
  `strace` refuses that option, and no trace when neither form attaches.

**The untraced line.** The runner prints `devbox-steps: untraced <step> <reason>` when a step
with `trace 1` starts and its trace cannot run: `strace is not installed`, `strace cannot
attach: <its last line>`, `DEVBOX_LEDGER_TOOLS names no directory` or `DEVBOX_LEDGER_TOOLS holds
no <file>`. It prints `devbox-steps: untraced <step> it runs <program>, which strace stops from
gaining its privilege` after a traced step failed and its log shows a setuid or setgid
program, and runs that step again untraced. A step named in an untraced line that sent no trace
gets a trace of one `partial - <reason>` line on the client, so its map keeps the reason.

**The transport.** After every step ended, the runner prints, for each traced step, the gzip of
its sorted, de-duplicated trace lines in base64 chunks of at most 65536 characters:
`devbox-steps: trace <step> <seq> <chunk>`. The client keeps these lines off the terminal, as it
keeps the result lines, and joins them. A step whose chunks are incomplete has no trace this run.
The host stores nothing and no verb changes.

- `<seq>` starts at 1, and no line gives the total. The client accepts a run of seqs from 0 or
  from 1, and a later line for one step and seq wins. A gap, or a gzip that does not decode
  whole, gives the step a trace of one `partial - the trace arrived incomplete` line, and its
  map keeps its earlier reads.
- Only a traced step whose outcome is `pass` or `fail` sends chunks.
- The client merges traces into the maps only after a complete gate.

**The map** (`devbox-map`). One file per step, `<git common dir>/devbox/maps/<step>.map`, one
field per tab, written by rename. It widens section 5.5:

```
map       1
context   <base hash>  <setup key>
untraced  <reason>                     the last run sent no usable trace
path      <id>  <repository path>
dir       <id>  <repository path>/
file      <test file>  <run-id of its last pass or ->  partial|complete  <ids>
step      <run-id of the step's last full trace or ->  partial|complete  <ids>  <traced under or ->
```

`<ids>` is a comma list of path and dir ids, or `-`. The token `setup` in it marks a read under
a setup output. The base hash is the base of the step key: the client version, the config, the
step line and the forwarded hashes. `<traced under>` is the hash of the client version, the
config and the step line the step's own trace was taken under. A line that breaks the format
makes the whole map unreadable. The file name, the context id every function now takes, and
`DEVBOX_TRACE_FORMAT` in place of the client version in both hashes are in
`docs/specs/2026-11-16-gate-overload-design.md`, section 6.

- `devbox_map_update <step> <run-id> <trace file> <mode> [<base> <setup key> [<traced under>]]`
  merges one run's trace. `<mode>` is `run`, `select` or `narrow`. `run` replaces the step
  line, and the other two add to its reads. A test file that ran replaces its line, with the
  run id when the record says it passed and `-` when it failed. A test file that the run's
  manifest no longer holds loses its line. A context that differs from the map's resets the
  run id of every file that did not run to `-`. A trace with no `read`, `list` or `setup` line
  keeps every earlier line and writes `untraced <reason>` from its first `partial` line. It
  returns 2 for a run id or a mode it refuses, and 1 when the trace cannot be read or the map
  cannot be written.
- `devbox_map_select <step> <manifest> [<base> <setup key>]` prints `<path>\t<reason>` per
  selected test file, with the reasons `changed`, `no trace`, `partial` and `read <path>`. A
  path the step's own process read counts for every test file. A test file the manifest no
  longer holds prints nothing. It returns 1 with no map, 2 for a map or manifest that cannot be
  read, and 3 when `<base>` differs from the map's, or the setup key differs and the map holds
  a `setup` read. The caller calls it only when the step's key changed, so a `partial` file is
  selected whenever an input of its step changed.
- `devbox_map_step_inputs <step>` prints the step's learned paths and directories, its test
  files included, one per line in byte order. It exits 1 with no map, a map that cannot be
  read, no step line, or a step line or any file line that is partial.
- The readers: `devbox_map_state` prints `none`, `bad` or `ok`. `devbox_map_step_traced`
  prints `<traced under>`, and exits 1 when the step line is missing, `partial`, or has `-` as
  its run id or its `<traced under>`. `devbox_map_untraced` prints the `untraced` reason.
  `devbox_map_test_files` prints the test files in map order. `devbox_map_reads_setup` is true
  when any line holds `setup`. `devbox_map_context` prints `<base> <setup key>`, and
  `devbox_map_step_run` the run id of the step line.

**The record** (`devbox-record`). The step line's mode is `full`, `narrowed`, `related` (3.3
records only), `selected` or `shard`. A step that carried because no test read a changed file is
`carried` with mode `selected`. A `file` line gains a sixth field, its seconds from the ledger,
or `-` for a file still open. The queries that carry, narrow and select skip every `shard` line.

**The steps file** (`devbox-steps-file`) fills `STEP_DIR`, `STEP_SHARDS` and `STEP_REQUIRES`
beside the 3.3 arrays. `STEP_SHARDS` defaults to 1, and `STEP_REQUIRES` holds the tokens
separated by spaces. `STEP_SELECT` stays empty, because `select=related` is ignored.

**The services** (`devbox-services`). `devbox_services_hook <run-id>` prints the bash the hooks
script runs in the workspace before the first step: it defines `devbox_services`, which the
step runner's `devbox_verify` calls with `devbox_services || return`, and which a `devbox run`
command calls before `devbox_environment`. It prints nothing when `DEVBOX_SERVICES` is empty or
`DEVBOX_SERVICES_LOCAL=1`. `devbox_services_local_up <run-id>` and `devbox_services_local_down
<run-id>` start and stop the docker containers of `--local`. Up returns 0, 2 when docker is
absent, 3 when a service did not answer, and 1 for another docker failure. The names of
`DEVBOX_SERVICE_ENV` are `postgres`, `redis`, `rabbitmq`, `minio` (the endpoint),
`minio-bucket`, `minio-access-key` and `minio-secret-key`.

**Workers.** The runner exports `DEVBOX_WORKERS` to every step, and appends the runner's worker
option by section 7. The hooks script exports `DEVBOX_WORKER_MEMORY` as a byte count.

### 5.7 A Worker or a node child that a vitest test starts (amendment, 2026-11-15)

The operator asked for this section on 2026-11-15. Rows A1 to A4 of section 15 check it.

**Why.** A consumer reported that most of the partial test files of one vitest suite were
partial only because a test started a `worker_threads` Worker. Section 5.4 marks a test file
partial on every `new Worker` and on every node child, and section 5.6 makes a step with one
partial file lose its learned inputs: any change anywhere in the repository runs that step
again. MEASURED 2026-11-15 on Node 22, the major the workspace image ships, under two vitest
majors and both pools:

- The hook already loads in a Worker a test starts, through `NODE_OPTIONS`, also when the
  Worker passes `execArgv: []`. It records nothing there, because the Worker has no vitest
  state, so the hook cannot tell which test file owns a read, and drops the read.
- The hook does not load in an `eval: true` Worker, nor in a Worker whose `env` option leaves
  out `NODE_OPTIONS`.
- The hook loads in a `node` child, direct or under a shell, and records nothing there for the
  same reason.
- A Worker's `process.on('exit')` does not run on `terminate()`, so a Worker cannot report
  at its end.
- With `isolate: false`, a Worker that one test file started and a later test file reuses
  recorded the later file's reads against the first file, and the later file was not marked
  partial. Today's hook gives that later file a complete trace that misses those reads, so a
  change to them would not select it.

**The handoff.** The parent hook gives the Worker or child the owning test file and a token
that is unique for each start:

1. On `new Worker`, the hook copies the Worker's `env` option, or `process.env` when it has
   none, adds `DEVBOX_TRACE_OWNER=<test file>` and `DEVBOX_TRACE_TOKEN=<token>`, and passes
   that copy. It never writes `process.env`, so two test files never share an owner. It
   writes `partial <test file> worker_threads <token>`.
2. On `spawn`, `execFile` or `fork` of node itself (`fork`, a program whose base name is
   `node`, or a script whose first line names node), the hook does the same in the options of
   that one call, adds `DEVBOX_TRACE_PARENT=<its own pid>`, and writes
   `partial <test file> child_process <token>`. A child under a shell, and everything `npx`
   and `npm exec` start, keep the plain `partial <test file> child_process` of section 5.4.
3. The hook in the Worker or child reads `DEVBOX_TRACE_OWNER` before vitest state, so every
   read there is owned by that test file. It writes `covered <test file> <token>` the moment
   it loads, never at exit. A node child writes it only when `process.ppid` equals
   `DEVBOX_TRACE_PARENT`, so a grandchild never confirms in its parent's place. It then
   removes the three variables from its own environment, so its own children start without
   them.
4. The Worker or child writes its own trace file by section 5.6
   (`vitest-<pid>[-<threadId>].trace`), which the runner already collects.
5. The runner removes each `partial <file> <reason> <token>` line whose `covered <file>
   <token>` line it holds, and each `covered` line, before it packs the trace. A token with no
   `covered` line keeps its `partial` line. The map format of section 5.5 does not change.

An `eval: true` Worker, a Worker started with `env: SHARE_ENV`, and a Worker or child whose
environment leaves out `NODE_OPTIONS` never confirm, so their owner stays partial. A failure
in this path leaves a file partial, which runs it; it never makes a file look complete.

**The shared Worker guard.** At the first `new Worker` or node child in a vitest worker, the
hook watches the current test file in vitest's state. When the file changes while a Worker or
child that the hook tagged for the earlier file is still alive, the hook writes `partial <new
file> shared worker`, without a token. A message the test posts to a live tagged Worker from
another file writes the same line. So a later file that may reach a shared Worker is partial,
never complete with reads missing.

**As built, wider than the text above.** Each choice marks more files partial, never fewer:

- The shared Worker guard watches every Worker or child started without `Sync` that marked a
  file partial, tokened or not.
- The parent also passes `DEVBOX_TRACE_ROOT`, and a Worker or child refuses a handoff without
  it, so a root guessed from another working directory never drops a read.
- A Worker accepts a handoff only when the token's pid is its own process.
- `pnpm`, `pnpx`, `yarn` and `corepack` keep the plain partial, as `npm` and `npx` do.

**Children that are not node.** `bash`, `git` and other programs keep the rule of section
5.4. Tracing each one with `strace` is not part of this amendment: it is slow, and it breaks
setuid programs and signal handling.

The change is in the client alone: `client/share/ledger/devbox-trace-hook.mjs` and the pack
step of `client/share/steps/devbox-steps`. No host file, no verb and no line the host reads
changes, so `DEVBOX_PROTOCOL_VERSION` stays and the release is a minor.

## 6. The plan

```bash
plan_step() {                                     # under DEVBOX_RERUN=changed
  local step="$1"
  key="$(step_key "$step")"                       # D4: traced inputs, setup key, line, config
  if record_has_pass "$key" "$step"; then plan=carry; return; fi
  [ -n "${STEP_RUNNER[$step]}" ] || { plan=run; return; }
  map="$(map_read "$step")" || { plan=run; reason="no map"; return; }
  for t in $(test_files_of "$step"); do           # the runner's test-file rule over the manifest
    if   is_new_or_changed "$t";               then sel "$t" changed
    elif last_failed "$t";                     then sel "$t" failed
    elif ! map_has "$t";                       then sel "$t" "no trace"
    elif map_partial "$t" && step_inputs_changed "$step"; then sel "$t" partial
    elif p="$(first_changed_read "$t")";       then sel "$t" "read $p"
    fi
  done
  if [ "$selected" -eq 0 ]; then plan=carry; reason="no test read a changed file"; return; fi
  plan=select                                     # the runner gets exactly these files
}
```

- `first_changed_read` compares each recorded path's hash in the manifest of the file's last pass
  with this run's manifest, and each recorded directory's file list.
- `--full` and `rerun=always` run every file, as in 3.3, and refresh every trace.
- `narrow=failed` keeps its 3.3 meaning: after an attributable failure only the failed files and
  the changed test files run. Under D2 that set is a subset of what selection gives, so `narrow`
  only matters for a step whose map is missing.
- A config file that every test reads, such as `vitest.config.*`, `conftest.py` or
  `package.json`, sits in every file's reads, so a change to it selects every file without a list.

## 7. Workers

```bash
step_workers() {                                  # in devbox-steps, when the step starts
  local share mem files
  share=$(( DEVBOX_TOKENS / runner_steps_running_now ))      # at least 1
  mem=$(( (workspace_memory_max - 4G) / DEVBOX_WORKER_MEMORY )) # at least 1
  files=$(selected_file_count "$1")
  echo "$(min "$share" "$mem" "$files")"
}
```

The vitest option is `--maxWorkers=<n>` (vitest 2, 3 and 4), with `--minWorkers=1` on vitest 2 and 3, whose minimum from the cores refused a lower maximum. The pytest option is `-n <n>` when
`import xdist` succeeds in the step's interpreter, and nothing otherwise. A command that already
holds `--maxWorkers`, `--pool-options`, `-n` or `--numprocesses` keeps its own value, and `--plan`
says so. A CPU pin by core number is never used: two workspaces on one host would pin the same
cores.

## 8. Services

| Service | Where it runs | Per run | Exported as (default) |
|---|---|---|---|
| `postgres` | the host's shared server, as today | a database and role, as today | `DATABASE_URL` |
| `redis` | inside the workspace, started by the runner, as today | the workspace's own server | `REDIS_URL` |
| `rabbitmq` | the host's shared broker, as today | a vhost named after the run id, made through the management API | `AMQP_URL` |
| `minio` | inside the workspace, a new image feature, started by the hooks script | a bucket named after the run id | `S3_ENDPOINT_URL`, `S3_BUCKET`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` |

The hooks script starts each service that is not running, waits for its answer for at most 60 s,
and fails the gate with `devbox verify: service <name> did not answer in 60 s` and exit 3 when one
does not. `devbox verify --local` and CI start `postgres`, `redis`, `rabbitmq` and `minio` as
docker containers on fixed images, and refuse with exit 2 and the missing service named when docker
is absent. The vhost and the bucket go when the run ends, and `gc-vhosts` removes any a killed run
left.

## 9. Result, probe and CI

- **`devbox result --failed-steps`** prints the names of the failed steps of the newest record.
  `--json` prints the whole record, built with `printf`, so the client needs no `jq`.
- **`devbox probe <rev>`** adds a worktree at `<rev>` under the git common dir, runs, per failed
  step of the newest record, that step's command on its failed files through `devbox run`, prints
  `probe <step> <path> pass|fail` per file and removes the worktree. A step that failed with no
  test file prints `probe <step> - unattributed`.
- **`devbox ci matrix`** reads `.devbox/steps` and prints one entry per step, and per shard for a
  step with `shards=`. A CI job runs `devbox verify --local --step <step> --shard <i>/<n>`. CI keeps
  no record between runs unless the workflow caches `<git common dir>/devbox/`, and then selection
  works there too.

## 10. The host half and the protocol

- **The image** gains `strace` in the base, with a probe, and a `minio` feature with a probe.
  `server/install.sh` deploys the probes as it deploys every probe.
- **The vhost of a run** is made and removed by the client through the broker's management port,
  which `ensure-workspace` already forwards. No verb changes.
- **No verb is added, removed or changed**, and `lib/devbox-lib.sh` is untouched, so the protocol
  stays 3.
- The image change needs a deploy before a gate can trace a step, and before a consumer declares
  `minio`. A host without `strace` runs the step untraced, by section 5.3. A host without the
  `minio` feature fails a gate that declares it with exit 3 and the service named.

## 11. Releases and the version effect

**Release 1, a minor (3.4.0, protocol 3).** Sections 3 to 10. `select=related` is ignored with a
warning. `inputs=` and `DEVBOX_SHARED_INPUTS` still work as overrides. The hosts are redeployed for
`strace` and `minio`. No consumer must bump, and every consumer bumps by the operator's choice.

**The migration.** Each consumer moves to 3.4.0 in one change of its own: it deletes everything of
section 4.3, writes `DEVBOX_SERVICES`, adds `dir=` where a step ran in a folder, and points its CI
at `devbox ci matrix`. Its landing script is replaced by the operator's landing tool, which reads
section 9. The list of consumers lives in the operator's deployment directory.

**Release 2, a major (4.0.0, protocol 4), with release 2 of the earlier spec.** It refuses
`DEVBOX_VERIFY`, `select=related`, `DEVBOX_NEEDS_POSTGRES` and `DEVBOX_DB_URL_VAR` with exit 2 and
a line that names the replacement.

## 12. What this does not do

- **No landing.** D12.
- **No scheduled full run.** D11.
- **No language beyond vitest and pytest for per-file selection.** A step of any other command is
  carried or run as a whole, by its traced inputs.
- **No split of one step across targets.**
- **No per-run step arguments.** A project expresses each suite as a step.

## 13. Risks

- **A read the trace misses carries a step that the change broke.** In-process tracing misses a
  child process, which section 5.4 marks partial, and a file read through a path the hook does not
  wrap. `--full` and a CI job that runs every step bound it, and the proofs of section 14 measure
  the miss rate before release.
- **Trace cost.** `strace` made a type check and a lint run from half again to several times as long in a
  workspace (P3), so D4 traces a step only when it has no valid trace or on `--full`. The audit hook
  and the fs hook run in-process; P1 and P2 measure them, and a runner whose trace costs more than
  10 % of its wall clock traces under the same rule as a step.
- **A child that reads the working tree without naming a file.** `git status` and `git diff` pass
  the rule of section 5.4. A test whose result depends on their output is selected only by its own
  reads. `--full` and a CI job that runs every step bound it.
- **Map size.** Several thousand test files with a few hundred reads each. The path table keeps one
  copy of each path, and one map per step replaces the old one.
- **A runner option that a runner version renamed.** The worker option and the file filter are
  tested on vitest 2, 3 and 4 and on pytest with and without xdist.

## 14. Proofs before the build

Each is a throwaway experiment on a devbox workspace. Its result goes into this spec as a
MEASURED paragraph before the code is written. A failed proof changes the section it names.

| ID | Question | Section |
|---|---|---|
| P1 | Does the pytest audit hook plus the import tracker give every test file its full read set under xdist `loadfile`, cache hits included, and what does it cost? | 5.1 |
| P2 | Does a `NODE_OPTIONS=--import` hook reach every vitest worker in the forks and the threads pools, tie each read to the right test file, and what does it cost? | 5.2 |
| P3 | Does `strace -f` run inside a Sysbox workspace and on a CI runner, and what does it cost on a type check and a lint? | 5.3 |
| P4 | How large is the map of a suite of a few thousand test files? | 5.5 |

## 15. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| P1 | the pytest trace gives each test file its full read set, cache hits included, at a measured cost | MEASURED on a workspace; the spec records the result | merged |
| P2 | the vitest trace reaches every worker of both pools and ties each read to its test file, at a measured cost | MEASURED on a workspace; the spec records the result | merged |
| P3 | `strace -f` runs in a Sysbox workspace and on a CI runner, at a measured cost | MEASURED; the spec records the result | merged |
| P4 | the map of a suite of a few thousand test files has a measured size | MEASURED; the spec records the result | merged |
| D1 | each test file's recorded reads hold its own reads and those of every module it imports, also when the module came from the cache | a pytest and a vitest fixture where two test files import one helper that reads a data file; both files list the data file | merged |
| D2 | a changed file selects exactly the test files that read it, plus new, changed and failed test files | a fixture edits a data file one test reads and finds that test alone passed to the runner | merged |
| D2a | a change to a config every test reads selects every test file with no list | the fixture edits the vitest config and the conftest and finds every file selected | merged |
| D2b | a file added to a directory a test lists selects that test | the fixture adds a file to a listed fixture directory | merged |
| D3 | a change no recorded read reaches carries the step with the reason `no test read a changed file`, and a missing map runs the step in full | a fixture edits an unread Markdown file, then removes the map | merged |
| D3a | a test file that started a child process is partial and is selected whenever its step's inputs changed | a fixture test runs a subprocess; an unrelated input change selects it | merged |
| D3b | the client never runs `vitest related`, and no record holds a pass of a runner step with zero tests run unless the plan said `no test read a changed file` | a test greps the runner's commands and the records of the fixture runs | merged |
| D4 | a step without `inputs=` learns its inputs from a trace and carries when none of them changed | a fixture lint step reads two files; an edit to a third file carries it, an edit to one of the two runs it | merged |
| D4a | a read under `node_modules/` or `.venv/` puts the setup key in the step's key | the fixture changes the lock file and finds the step `run` | merged |
| D4b | a step that cannot be traced runs as in 3.3 and `--plan` names the reason | a fixture with `strace` absent | merged |
| D5 | a runner step gets a worker option from its grant share, the memory cap and its file count, unless its command sets one | `tests/test-steps-runner.sh` reads the composed commands for a 12-token grant with two runner steps running | merged |
| D6 | a `dir=` step runs in its folder, and its selected and failed files reach the runner relative to that folder and the record relative to the root | a fixture with a pytest suite in a subfolder fails one file and narrows to it | merged |
| D7 | a resumed or selected vitest step runs the files it was given in a project that sets its own `exclude` | a fixture project with its own `exclude`, on vitest 2, 3 and 4 | merged |
| D8 | each declared service answers before the first step, with its URL under the chosen name, and a per-run vhost and bucket that go when the run ends | a gate with all four services prints each variable's name and finds the vhost and bucket gone after | merged |
| D8a | a service that does not answer in 60 s fails the gate with exit 3 and its name | a stub service that never answers | merged |
| D9 | `devbox result --failed-steps` and `--json` print the newest record's failed steps and files | `tests/test-record.sh` | merged |
| D9a | `devbox probe <rev>` runs each failed test file at that revision and prints one line per file | a fixture fails a file on a branch and passes it at main | merged |
| D10 | `devbox ci matrix` prints one entry per step and shard, and `--shard i/n` runs a disjoint part of a runner step's files whose union is all of them | a test runs every shard of a fixture and unions the files | merged |
| D11 | the client starts no run by itself: no timer, no age rule | `git grep` finds no schedule and no age comparison in the client | merged |
| R1 | `README.md` and `packaging/client/README.md` document D1 to D10, the new keys and attributes, and the changed `inputs=` and `select=` | read both | released |
| R2 | the `AGENTS.md` layout table names every new file, and the definition of done covers each new executable | read the table and the shellcheck command | merged |
| R3 | `tools/export-client.sh` ships the trace hooks and the new libexec files | export into a scratch directory and list it | released |
| R4 | the image holds `strace` and the `minio` feature, each with a probe that passes on every host | `devbox doctor` from a consumer | deployed |
| R5 | release 1 is a minor that keeps protocol 3 | `VERSION` reads 3.4.0, `DEVBOX_PROTOCOL_VERSION` reads 3, `lib/devbox-lib.sh` matches 3.3.1 | released |
| R6 | every consumer on the operator's list runs on 3.4.0 with nothing of section 4.3 left, and a real gate passes, and a docs-only change carries or selects only the tests that read it | per consumer: its files, one real gate, and `devbox verify --plan` after a docs edit | proven |
| R7 | release 2 refuses `DEVBOX_VERIFY`, `select=related`, `DEVBOX_NEEDS_POSTGRES` and `DEVBOX_DB_URL_VAR` with exit 2, and moves protocol 4 and the major | a test of each refusal; `VERSION` 4.0.0 | released |
| A1 | a vitest test's `worker_threads` Worker records its reads for the test file that started it, and that file is complete when the Worker's hook confirmed; asked by the operator on 2026-11-15 | `tests/test-trace-vitest.sh` starts a Worker that reads a fixture file, also one ended by `terminate()`, and finds the read under the test file and no `partial` line | merged |
| A1a | an `eval: true` Worker, a `SHARE_ENV` Worker and a Worker whose `env` leaves out `NODE_OPTIONS` leave their test file partial | one fixture case for each | merged |
| A2 | a `node` child that a test starts directly records its reads for that test file, while a child under a shell, everything `npx` starts, and a grandchild leave the file partial; asked by the operator on 2026-11-15 | `tests/test-trace-vitest.sh` cases for `fork`, a `node` child, `sh -c node` and a grandchild | merged |
| A3 | with `isolate: false`, a test file that runs while a Worker or child tagged for an earlier file is alive, or posts to such a Worker, is partial with `shared worker`; asked by the operator on 2026-11-15 | a fixture with `isolate: false` in which two files share one Worker finds the second file partial | merged |
| A4 | the runner drops each tokened `partial` line that a `covered` line confirms, keeps every unconfirmed one, and the map format does not change | `tests/test-steps-trace.sh` packs a trace with one confirmed and one unconfirmed token, and `tests/test-map.sh` reads the result unchanged | merged |
| A5 | the Worker and child handoff works under real vitest on the image's Node major, in both pools | the real-vitest rows of `tests/test-trace-vitest.sh` under `DEVBOX_TEST_VITEST_INSTALLS` | merged |
