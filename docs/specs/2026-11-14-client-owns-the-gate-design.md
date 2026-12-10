# The client owns the gate: one interface for running, re-running and verifying

Date: 2026-11-14
Status: in-progress: 3.3.0 is released (R6, R8) and deployed on every target (R9, devbox doctor passes from a consumer); R10 has one consumer migrated on a branch, and R11 waits for every consumer
Subject: every consumer's verify wrapper moves into the devbox client, and a project keeps only the description of its tests, in `.devbox/`

Status note (2026-11-14): the operator approved the spec with four changes, written into the
text and numbered A1 to A4 in section 13. A1: one step line may expand to one step per module
(`each=`). A2: one setting, `DEVBOX_RERUN`, steers how much re-runs, with a project default, a
per-step override and a per-run override, and its global default is `changed`. A3: a vitest step
may let vitest pick the test files that import the changed files (`select=related`); a pytest step
stays at module level. A4: `changed` is the default.

R5, MEASURED 2026-11-14 with a current npm and node: in a git worktree at
`<main>/.claude/worktrees/wt` with no `node_modules/` of its own, `npm run verify` (the script
`devbox verify`) and `npx --no-install devbox verify` both ran `<main>/node_modules/.bin/devbox`.
No network was used.

D4, MEASURED 2026-11-14 on a devbox host: `devbox-steps` ran a four-step plan with a real vitest
and a real pytest, in a project with `.devbox/config.env` and no vitest or pytest config file.
Both runners wrote ledger `file` lines through the appended reporter and `-p devbox_ledger`.
The `related` step ran `vitest related --run src/a.js` and only the test that imports
`src/a.js`. The `narrow` step ran only its one named pytest file. A failing pytest file made
the runner exit 1.

Where the code differs from this text (2026-11-14, the build on feat/client-owns-the-gate). The
code is what a reader should trust.

- **The steps file.** `devbox-steps-file` takes an optional root argument. It also refuses a
  repeated attribute, an empty value and an empty list entry. The source text a step's key
  hashes holds the attributes in one fixed order and leaves `each=` out.
- **The runner.** It needs bash 4.3 for `wait -n`, so it refuses the bash 3.2 of macOS. A
  stop sends TERM, then KILL after 10 s. Carried steps print their result lines at the end.
  The first line of each step log is the final command. A ledger `step` line carries no exit
  code. A plan in which exactly one step runs streams that step's output live, once.
  `DEVBOX_STEPS_STEP_LINES=0` stops the runner's own `step` line for the `DEVBOX_VERIFY` step,
  which writes its own ledger.
- **`DEVBOX_VERIFY` beside `.devbox/steps`.** It may be empty there, and then the
  `devbox_verify` hook exits 2. The step hooks travel in `devbox_hooks_script`, so the setup
  stdin and the RunPod provision script carry them too.
- **Each step runs in its own bash.** Only the names `DEVBOX_ENVIRONMENT` exports reach a step,
  and a forwarded name counts toward a key only when it is exported.
- **The plan.** A `carried` step counts as a pass. Narrowing needs the manifest of the failing
  run, and the test-file rule includes the runner's file extension. `related` needs no change to
  a shared input and a passed key in the old manifest. An `after=` name that is not planned is
  dropped. A lookup error, or a file listing that fails, runs the step in full with a warning
  and writes `complete 0`.
- **The record.** A file can have the outcome `open`. A `resumed` step is written as `pass`. An
  all-carried record has target `-`. A run that never reached `go` writes no record. A stopped
  or cancelled record holds step lines only for the steps that printed a result. D10a also
  applies to `--local`. A gate that prints no result lines keeps its raw status and writes
  `complete 0`. The ledger names no step for a file, so a file line goes to the running steps
  of its runner, then to those whose inputs hold it.
- **One run id per invocation.** The resume after a stop starts by `exec`, keeps the run id
  and writes one record. As a child process it would have been cancelled as the older gate.
- **Cancel.** A queued ticket of the older run is not removed; it ends when its client exits.
  The pool prints `the watchdog stopped this gate: cancelled by a newer gate of this checkout`.
  Three reaches are missing. The verb cannot reach an older gate on a rented Hetzner server
  whose client is gone, because its address is unknown before `hetzner_ready`. `--local` and
  `devbox cancel` without a `.devbox.env` reach no remote target. An older gate in its sync or
  its setup takes the TERM only when that command returns, so the newer gate starts after its
  30 s grace. The cancel verb frees the older gate's grant at once. A gate after `go`, on a
  deployed target, a RunPod pod or this laptop, stops at once: the RunPod and local gates run
  as background jobs for that reason.
- **The gate code.** A gate that ends non-zero with no `fail` result keeps its own code, so a
  session cut during the result block never reads as green.
- **Signals.** Under `DEVBOX_STRICT=1`, 143 (TERM) and 130 (INT on a local gate) pass through
  unmapped.
- **`devbox compare`** passes `--full` to both gates.
- **Config.** `DEVBOX_RERUN`, `DEVBOX_SETUP_INPUTS` and `DEVBOX_SHARED_INPUTS` come from the
  committed config only. A setup key that cannot be written warns and the setup still passes.
- **Tests.** The end-to-end cases live in `tests/test-verify-steps.sh` and
  `tests/test-verify-cancel.sh`, beside the unit files section 5.1 names. Four older test files
  export `DEVBOX_RERUN=full`, because an unchanged tree now carries.

This spec continues `docs/specs/2026-11-13-resumable-gates-design.md`. That spec gave the client
a ledger of finished steps and test files. This one gives the client the step graph, the result
record, the carry of unchanged steps, the re-run of failed tests, the one-gate-per-checkout
cancel and the setup skip. Each consumer had written these for itself.

## 1. Why

No consumer repository calls `devbox verify` directly. Each puts its own wrapper in front of
the client, in one of a few shapes:

| Wrapper family | Shape |
|---|---|
| scripts in the project's own language | several files that plan, run, retry and record a gate |
| copies of those scripts | the same design, copied between projects, which already disagree |
| a driver inside another tool | a second devbox client, with its own record cache and exit-code map |

The copies of one design already disagree, and three incidents show the cost of a copy that
nobody updates with the client:

- **A false cancel, MEASURED 2026-11-14.** An agent wrapped a full gate in a time limit of its
  own, and the limit sent SIGTERM. The wrapper reported every SIGTERM as a cancel by a newer
  gate of the checkout, so the agent reported that another session had cancelled its
  check. No other session had.
- **A cancel that never ran, MEASURED 2026-11-14.** The same wrapper cancels an older gate on the
  host over a root ssh login. It reads a key that the current client refuses, so it failed on
  every run and cancelled nothing. It also bypassed the gate account, which `AGENTS.md` forbids for a client.
- **A grant thrown away, MEASURED 2026-11-14.** A one-file test run waited a long time, then the
  host released its grant because the sync and the full `npm ci` passed
  `DEVBOX_HOLD_PREP_SECONDS`. A second try on another target lost about as long the same way.
  The third try, on the warm lane, passed in about a fifth of the first wait. The setup reinstalled every package of the lock file on
  every run, warm workspace or not. At that moment the deployed targets had nearly every token
  granted, and one target had all its tokens granted while most of its cores sat idle.

`.claude/rules/simplicity-first.md` says two copies is the trigger to refactor.

## 2. The decision

- **D1. One interface.** A developer, an agent, a landing script and CI type `devbox verify`, and
  nothing else, to judge a checkout. `devbox run -- <command>` runs one command. No consumer
  keeps a dispatch script.
- **D2. A project describes its tests, and nothing else.** It writes `.devbox/config.env` (the
  keys of today, and four new ones in section 4.1), `.devbox/exclude` (as today) and a new
  `.devbox/steps`: the steps of its gate, their order and the files each step reads. Every
  mechanism that runs, re-runs, cancels, records or judges those steps is the client's.
- **D3. The step graph runs in the client's own runner.** `devbox-steps`, a bash program the
  client ships, runs the steps in the workspace (or on this machine with `--local`), in parallel
  by the graph, with one log per step. It writes the ledger of the resumable-gates spec for
  every step by itself, so no project calls `devbox-ledger` by hand.
- **D4. Node and Python are equal.** The client ships as the npm package and as the Python
  distribution it ships today. A step may name its test runner (`runner=vitest` or
  `runner=pytest`), and the client wires its ledger plug-in into that runner on the command line.
  A project changes no test configuration file.
- **D5. A step that its inputs did not change is carried.** Each step has a key: the hash of the
  files it reads (its `inputs`), the shared inputs, the config and the client version. A step
  whose key equals the key of a passed step in any complete record does not run again. When
  every step carries, the gate is green and no host is asked.
- **D6. A failed test step may re-run only its failed files.** Opt-in per step, with
  `narrow=failed`, and only when the earlier failure was attributable to named test files
  (section 6.4).
- **D12. One step line may stand for one step per module (A1).** `each=apps/*/` expands the line
  once for each directory that matches, with `{dir}` and `{name}` in its name, inputs and
  command. A change inside one module then runs only that module's steps, and every step whose
  inputs or shared inputs hold the changed file.
- **D13. One setting steers how much re-runs (A2, A4).** `DEVBOX_RERUN` is `changed` or `full`.
  `changed` applies D5, D6 and D14. `full` runs every step in full. The project sets its default
  in `.devbox/config.env`, a step may say `rerun=always`, and one run may pass `--full` or
  `--changed`, or set `DEVBOX_RERUN` in its environment. A flag wins over the environment, the
  environment over the config, and the config over the global default, `changed`. A step with
  `rerun=always` runs in full under both values.
- **D14. A vitest step may run only the tests that import the changed files (A3).** With
  `select=related`, a vitest step whose inputs changed since its last pass runs `vitest related`
  on the changed files of its inputs. vitest reads its own import graph. The client reads none. A
  pytest step has no such graph and stays at module level, through D12.
- **D7. One gate per checkout.** A new `devbox verify` cancels the older `devbox verify` of the
  same worktree, on this machine and on its target, through a new gate verb `cancel`. A cancelled
  gate says so, with its own exit code, and a gate stopped by anything else says that instead.
  `devbox run` is never cancelled this way, because lanes exist so that runs of one worktree can
  run at once.
- **D8. The setup runs only when its inputs changed.** `DEVBOX_SETUP_INPUTS` names the lock
  files. When their hash equals the hash of the last setup that passed in this workspace, the
  setup is skipped.
- **D9. A released grant queues once more.** When the host releases a grant before `go`, the
  client starts the run again once, on the lane the first try warmed. Merged on local `main`
  (section 9).
- **D10. The record is the client's, and plain text.** The client writes one record per gate
  under the git common dir, in the tab-separated style of the ledger. `devbox result` prints it.
  No consumer parses a record line of its own again.
- **D11. A laptop never runs a gate by accident.** With no `.devbox.env`, `devbox verify` runs
  the gate here only when `CI` is set or `--local` is given, under the new key
  `DEVBOX_LOCAL_GATE` (section 4.1).

## 3. The interface

| Command | What it does |
|---|---|
| `devbox verify` | plan the gate (section 6.2), cancel this checkout's older gate, run every step that does not carry, record the result, exit 0 only when every step passed or carried |
| `devbox verify --full` | this run is `DEVBOX_RERUN=full`: carry nothing, narrow nothing, select nothing |
| `devbox verify --changed` | this run is `DEVBOX_RERUN=changed`, whatever the config says |
| `devbox verify --fresh` | `--full`, and discard the ledger of an unfinished gate, as today |
| `devbox verify --step <name> ...` | run only the named steps, as CI shards do. The record is partial and never makes the gate green |
| `devbox verify --local` | run the same steps on this machine with the same runner and the same record |
| `devbox verify --plan` | print what each step would do (`carry`, `narrow <n> files`, `run`) and why. Nothing runs |
| `devbox run -- <command>` | as today: one command in a lane of this worktree |
| `devbox result` | print this checkout's newest record: one line per step with its outcome, seconds and code |
| `devbox result --failed-files [<step>]` | print the failed test files of the newest record, one per line, for a landing script's probe |
| `devbox result --log <step>` | print the saved log of one step of the newest record |
| `devbox cancel` | cancel this checkout's running gate, here and on its target |

The last line of `devbox verify` is one of two, and a script reads the exit code, never the text:

```
devbox: green (5 steps: 3 ran, 2 carried)
devbox: red (test failed: 3 files; typecheck failed)
```

### 3.1 Exit codes

The codes of `README.md` "Exit codes" stay. One is new:

| Code | Strict | Meaning |
|---|---|---|
| 14 | 79, `::devbox-infra::cancelled` | a newer `devbox verify` of this checkout, or `devbox cancel`, cancelled this gate. Not a test result |

A gate that a signal stops for any other reason exits 128 plus the signal, as a shell does, and
prints `devbox verify: stopped by SIGTERM`. It never claims a newer gate.

## 4. What a project defines

### 4.1 `.devbox/config.env`

Every key of today stays, `DEVBOX_VERIFY` until release 2 (section 10). Four keys are new:

| Key | Default | Meaning |
|---|---|---|
| `DEVBOX_RERUN` | `changed` | `changed` skips, narrows and selects by section 6.2; `full` runs every step in full (D13) |
| `DEVBOX_SETUP_INPUTS` | empty: the setup runs on every run | files whose content decides whether `DEVBOX_SETUP` must run again |
| `DEVBOX_SHARED_INPUTS` | empty | files that every step reads, such as a lock file or a base tsconfig. A change to one runs every step |
| `DEVBOX_LOCAL_GATE` | `always` in release 1, `ci` in release 2 | with no `.devbox.env`: `always` runs here, `ci` runs here only when `CI` is set or `--local` is given and otherwise exits 2, `never` always exits 2 |

### 4.2 `.devbox/steps`

One step per line. `#` starts a comment line. The words before `--` are the step's name and its
attributes. The words after `--` are its command, which the workspace bash runs as written.

```
<name> [each=<dir>/] [after=<step>,<step>] [inputs=<path>,<path>] [runner=vitest|pytest]
       [narrow=failed] [select=related] [rerun=always] -- <command>
```

| Attribute | Default | Meaning |
|---|---|---|
| `each` | none | a directory pattern that ends in `/`, such as `apps/*/`. The line becomes one step per matching directory that holds at least one synced file, in sorted order. `{dir}` (the directory, with its `/`) and `{name}` (its last part) are replaced in the name, `inputs`, `after` and the command. The name must hold `{name}` |
| `after` | none | the step starts when each named step has ended, passed or not. A name that holds `{name}` means the same module's step on an `each` line, and every module's step elsewhere |
| `inputs` | every synced file | the files the step reads. A path that ends in `/` is that directory and everything under it. Any other path is a bash pattern in which `*` also matches `/` |
| `runner` | none | the command is a vitest or a pytest run. The client appends the ledger plug-in, and on a resume, a narrowed run or a selected run the file filters (section 6.4) |
| `narrow` | none | `failed`: re-run only the failed files when section 6.4 allows it. Needs `runner` |
| `select` | none | `related`: run only the tests that import a changed input file (D14). Needs `runner=vitest`, and the command must hold `vitest run` once |
| `rerun` | none | `always`: the step runs in full whatever `DEVBOX_RERUN` says (D13) |

A name is `[a-z0-9][a-z0-9:_-]*` after expansion, unique in the file. A step with `runner` must
end where that runner's options may follow: `npx vitest run --project api`, not `npm test`. An
`each` pattern that matches no directory is an error. The client refuses a file that breaks one
of these rules, by line number, with exit 2, before any target is asked.

A monorepo whose modules each get their own type check and test step, so a change in one app
runs that app's steps alone:

```
# .devbox/steps
typecheck:{name}  each=mods/*/  inputs={dir},shared/         -- npx tsc -p {dir}tsconfig.json --noEmit
test:{name}       each=mods/*/  runner=vitest select=related narrow=failed inputs={dir},shared/ -- npx vitest run --project {name}
smoke             rerun=always  runner=vitest                -- npx vitest run --project smoke
```

A Node project:

```
# .devbox/steps
format      inputs=src/,.prettierrc                               -- npm run format:check
typecheck   inputs=src/,tsconfig.json                             -- npm run typecheck
lint        inputs=src/,eslint.config.js                          -- npm run lint
test        runner=vitest narrow=failed inputs=src/               -- npx vitest run
build       inputs=src/                                           -- npm run build
```

A Python project:

```
# .devbox/steps
fmt         inputs=src/,tests/,pyproject.toml                     -- uv run ruff format --check
lint        inputs=src/,tests/,pyproject.toml                     -- uv run ruff check
typecheck   inputs=src/,pyproject.toml                            -- uv run mypy src
test        runner=pytest narrow=failed inputs=src/,tests/        -- uv run pytest -n "$PYTEST_WORKERS"
```

A mixed project orders a Python suite after the vitest run, because both use the workspace
Postgres:

```
test        runner=vitest inputs=web/                             -- npx vitest run
service     runner=pytest after=test inputs=service/              -- uv run --project service pytest -n 4
```

### 4.3 What leaves each consumer

| Leaves | Replaced by |
|---|---|
| the dispatch script and its own cancel of an older gate | D7 and the `cancel` verb |
| the record and its cache | D10 and section 7 |
| the plan from changed paths, a monorepo tool's affected-project list and the global-input list | `inputs`, `DEVBOX_SHARED_INPUTS` and D5 |
| the retry plan and the failed-file selection | D6 |
| the parallel step runner | `devbox-steps` and `after=` |
| the pytest and vitest report readers | the ledger plug-ins the client already ships |
| setup hash checks of its own | `.devbox/steps` and `DEVBOX_SETUP_INPUTS` |
| a grep for a verdict line in a landing script | the exit code of `devbox verify` |
| its own lookup of the client | the package manager's own `npx devbox` and `uv run devbox` |

What stays in a consumer: its `.devbox/` files, its landing script (git work), and any test
helper that runs inside a step.

## 5. Layout

### 5.1 The client

```
client/
  bin/devbox                    + result, cancel
  libexec/
    devbox-verify               the flow of section 6.1; DEVBOX_VERIFY becomes one step named `verify`
    devbox-steps-file           NEW, sourced: parse and check .devbox/steps (section 4.2)
    devbox-plan                 NEW, sourced: step keys, carry, narrow (section 6.2)
    devbox-record               NEW, sourced: write, read and prune records (section 7)
    devbox-cancel               NEW, sourced: the checkout's gate marker, the signal, the verb (section 6.5)
    devbox-result               NEW: `devbox result`
    devbox-run                  unchanged
    devbox-config               + DEVBOX_SETUP_INPUTS, DEVBOX_SHARED_INPUTS, DEVBOX_LOCAL_GATE
  share/
    ledger/                     unchanged: devbox-ledger, vitest-ledger.mjs, devbox_ledger.py
    steps/devbox-steps          NEW: the runner of section 6.3, on the host and with --local
server/
  bin/devbox-gate               + verb `cancel <slug> <machine-id> <run-id>`
  libexec/gate-root             + verb `cancel`: the grant of that run id, then `devbox-pool stop`
tests/
  test-steps-file.sh            NEW
  test-plan-carry.sh            NEW
  test-steps-runner.sh          NEW
  test-cancel.sh                NEW
  test-record.sh                NEW
  test-setup-inputs.sh          NEW
```

### 5.2 A consumer after the migration

```
<consumer>/
  .devbox/
    config.env                  DEVBOX_PROJECT, tokens, REQUIRES, SETUP, SETUP_INPUTS, SHARED_INPUTS, ...
    steps                       the gate
    exclude                     as today
  package.json                  "verify": "devbox verify", "remote": "devbox run --"
                                (or pyproject.toml: devbox-client in the dev group, `uv run devbox verify`)
```

### 5.3 What lives where at run time

| Path | Machine | Holds |
|---|---|---|
| `<git common dir>/devbox/records/<run-id>.record` | laptop | the record of one gate (section 7) |
| `<git common dir>/devbox/records/<run-id>.log` | laptop | the gate's output as it streamed, for `devbox result --log` |
| `<private dir>/gates/<lane-1 slug>.gate` | laptop | the running gate of this worktree: pid, pid identity, run id, target |
| `/home/dev/.devbox/ledger/<project>.ledger` | workspace | the ledger, as the resumable-gates spec defines it |
| `/home/dev/.devbox/logs/<run-id>/<step>.log` | workspace | one log per step |
| `/home/dev/.devbox/setup/<project>.key` | workspace | the setup-input hash of the last setup that passed |

## 6. Pseudocode

The blocks are bash-shaped pseudocode. They fix the order and the rules. They are not the code.

### 6.1 `devbox verify`

```bash
devbox_verify() {
  parse_args                              # --fresh --step --local --plan --target
  config_load                             # .devbox/config.env, .devbox.env, as today
  steps_file_load                         # .devbox/steps, or DEVBOX_VERIFY as one step `verify`
  run_id="$(devbox_run_id)"               # as today; exported to the gate as DEVBOX_RUN_ID

  if [ -z "$DEVBOX_ENV" ] && ! local_gate_allowed; then
    die 2 "no .devbox.env, and DEVBOX_LOCAL_GATE=$DEVBOX_LOCAL_GATE refuses a gate on this machine"
  fi

  plan_build "$(rerun_setting)" "${STEPS_ASKED[@]}"   # section 6.2: carry | narrow | related | run
  [ "$PLAN_ONLY" = 0 ] || { plan_print; exit 0; }
  if plan_all_carried; then
    record_write_carried "$run_id"
    echo "devbox: green (${#STEPS[@]} steps: 0 ran, ${#STEPS[@]} carried)"
    exit 0
  fi

  cancel_older_gate                       # section 6.5
  gate_marker_write "$run_id"

  if local_run; then
    devbox-steps "$PLAN" | record_tee "$run_id"         # same runner, this machine
  else
    choose_target; join_targets; wait_for_grant         # as today, with D9's one re-queue
    sync
    setup_if_inputs_changed                             # section 6.6
    send_go_with_hooks "devbox-steps" "$PLAN"           # the runner and the plan travel in the hooks
    stream_gate | record_tee "$run_id"
    ledger_fetch                                        # the `ledger` verb, after every gate
  fi

  record_write "$run_id" "$PLAN" "$LEDGER"              # section 7
  gate_marker_remove
  record_verdict_line                                   # `devbox: green (...)` or `devbox: red (...)`
  exit "$GATE_CODE"
}
```

### 6.2 The plan

```bash
plan_build() {
  local rerun="$1"; shift
  files="$(sync_file_list)"                       # the list the sync already builds
  ids="$(object_ids "$files")"                    # git ls-files -s for clean tracked files,
                                                  # git hash-object --stdin-paths for the rest
  for step in "${STEPS[@]}"; do
    key[$step]="$(sha256 \
      "$(client_version)" \
      "$(cat .devbox/config.env)" \
      "$(steps_line "$step")" \
      "$(forwarded_env_hashes)" \
      "$(grep_inputs "$step" "$ids")" \
      "$(grep_shared_inputs "$ids")")"

    if [ "$rerun" = full ] || [ "${rerun_attr[$step]}" = always ]; then
      plan[$step]=run; continue                   # D13: full, or a step that always runs
    fi
    if record_has_pass "${key[$step]}" "$step"; then plan[$step]=carry; continue; fi
    if narrow_allowed "$step"; then
      plan[$step]="narrow $(narrow_files "$step")"; continue
    fi
    if related_allowed "$step"; then              # D14: select=related, a pass to compare with
      plan[$step]="related $(changed_inputs_since_last_pass "$step")"; continue
    fi
    plan[$step]=run
  done
}

rerun_setting() {                                 # D13: flag, then environment, then config
  [ -n "$RERUN_FLAG" ] && { echo "$RERUN_FLAG"; return; }
  [ -n "${DEVBOX_RERUN_ENV:-}" ] && { echo "$DEVBOX_RERUN_ENV"; return; }
  echo "${DEVBOX_RERUN_CONFIG:-changed}"
}

related_allowed() {
  [ "${select[$1]}" = related ] || return 1
  last_pass="$(record_last_pass_of "$1")"         # any key; the step must have passed once
  [ -n "$last_pass" ] && [ -n "$(changed_inputs_since_last_pass "$1")" ]
}
```

`changed_inputs_since_last_pass` compares the step's input files in this run's manifest with the
manifest saved beside the record of that pass (section 7), and prints each path that is new or
whose hash differs. A deleted input makes `related_allowed` false, so the step runs in full.
`--fresh` sets `RERUN_FLAG=full`.

`record_has_pass` searches every complete record of the git common dir, newest first, so a
key that passed on another branch or in another worktree carries too. The key holds the exact
content of every input, so the branch adds nothing.

### 6.3 `devbox-steps`, in the workspace

```bash
devbox-steps() {                                  # reads the plan on stdin
  read_plan                                       # name, plan, after, runner, command per step
  for step in carried steps; do echo "devbox-steps: result $step carried 0 0"; done
  while steps remain; do
    for step in steps whose `after` steps all ended; do
      start_step "$step" &                        # one background job per step
    done
    wait -n                                       # one step ended
    progress_line                                 # "[143 s] lint passed (41 s); running: typecheck test"
  done
  summary_table                                   # one line per step: outcome, seconds, code
  for step in failed steps; do
    echo "== $step: /home/dev/.devbox/logs/$DEVBOX_RUN_ID/$step.log"
    cat "$log"                                    # streams back; the client keeps a copy
  done
  exit "$([ no step failed ] && echo 0 || echo 1)"
}

start_step() {
  local step="$1" cmd="${command[$step]}"
  case "${runner[$step]}" in
    vitest)
      cp "$DEVBOX_LEDGER_TOOLS/vitest-ledger.mjs" node_modules/.devbox-ledger/
      cmd="$cmd --reporter=default --reporter=./node_modules/.devbox-ledger/vitest-ledger.mjs"
      cmd="$cmd $(file_filters "$step")" ;;       # --exclude <passed file> on a resume,
                                                  # the failed files as filters when narrowed
    pytest)
      export PYTHONPATH="$DEVBOX_LEDGER_TOOLS${PYTHONPATH:+:$PYTHONPATH}"
      cmd="$cmd -p devbox_ledger $(file_filters "$step")" ;;
  esac
  ledger step "$step" start
  bash -c "$cmd" >"$log" 2>&1; rc=$?
  ledger step "$step" "$([ "$rc" = 0 ] && echo pass || echo fail)" "$SECONDS" "$rc"
}
```

The vitest reporter goes into `node_modules/.devbox-ledger/`: inside the project folder, which
vitest 3.2 requires of a reporter path (resumable-gates spec, section 4.2), and in a directory
the sync never touches. The ledger format does not change. A step's exit code reaches the client
on one stdout line per step, `devbox-steps: result <name> <pass|fail|resumed> <seconds> <code>`,
which the client keeps out of the display and reads into the record.

A `related` step rewrites the one `vitest run` of its command to `vitest related --run`, and
appends the changed files after its options. MEASURED 2026-11-14 on a devbox workspace, with
vitest majors 2, 3 and 4: `vitest related --run --reporter=default
--reporter=./node_modules/.devbox-ledger/vitest-ledger.mjs src/a.js` ran only the one test file
that imports `src/a.js`, and the ledger got its `start` and `pass` lines. `vitest run --exclude
<file>` left that file out on all three. A `narrow` step appends its failed files as file
filters, for vitest and for pytest alike. On a resume, a step whose ledger says `pass` is not
started, and prints `result <name> resumed`.

### 6.4 Narrowing a failed test step

```bash
narrow_allowed() {
  local step="$1" last
  [ "${narrow[$step]}" = failed ] && [ -n "${runner[$step]}" ] || return 1
  last="$(record_last_of "$step")"               # this step's newest result, any record
  [ "$(field outcome "$last")" = fail ] || return 1
  [ "$(field code "$last")" = 1 ] || return 1     # a runner's "tests failed", not a crash
  [ "$(record_failed_files "$last" | wc -l)" -gt 0 ] || return 1
  ! record_open_files "$last"                     # no file was mid-run when it ended
}

narrow_files() {                                  # the failed files, and every test file of
  record_failed_files "$(record_last_of "$1")"    # this runner that changed since that record
  changed_test_files_since "$(record_last_of "$1")" "${runner[$1]}"
}
```

A narrowed step that passes is recorded `pass narrowed`. It counts toward this gate's green and
carries as any pass does. A landing script that wants every test file from one run passes
`--fresh`.

### 6.5 One gate per checkout

```bash
cancel_older_gate() {
  marker="$PRIVATE/gates/$LANE1_SLUG.gate"
  [ -f "$marker" ] || return 0
  read -r old_pid old_identity old_run old_target <"$marker"
  gate_marker_write "$run_id"                     # by rename, BEFORE the signal, so the old
                                                  # gate reads a newer pid in its trap
  if pid_alive_as "$old_pid" "$old_identity"; then
    kill -TERM "$old_pid"
    wait_until_gone "$old_pid" 30
  fi
  if [ -n "$old_target" ]; then                   # the old client may be gone, its gate not
    devbox_gate_on "$old_target" cancel "$LANE1_SLUG" "$MACHINE_ID" "$old_run" || \
      echo "devbox verify: could not cancel the older gate $old_run on $old_target: <reason>"
  fi
}

on_term() {                                       # the TERM trap of every devbox verify
  read -r pid _ <"$marker" 2>/dev/null
  if [ "$pid" != "$$" ] && pid_alive "$pid"; then
    send_cancel_for_own_run                       # the cancel verb on this gate's target
    echo "devbox verify: cancelled by a newer gate of this checkout (pid $pid)"; die 14
  fi
  send_cancel_for_own_run
  echo "devbox verify: stopped by SIGTERM"; exit 143
}
```

On the host, `cancel <slug> <machine-id> <run-id>`:

```bash
gate_root_cancel() {
  require_safe_name "$slug"; require_machine_id "$mid"; require_run_id "$run"
  grant="$(devbox-pool snapshot | find_grant run_id="$run" label="$slug" machine="$mid")"
  [ -n "$grant" ] || { echo "no running gate $run"; exit 1; }
  devbox-pool stop "$(pid_of "$grant")" "$(start_of "$grant")" "cancelled by a newer gate of this checkout"
}
```

The stopped gate's own client, if it still lives, reads the pool's stop line, sees the cancel
reason and exits 14, not 10.

### 6.6 The setup skip

```bash
setup_if_inputs_changed() {                       # inside the hooks script, in the workspace
  want="$(sha256 "$DEVBOX_SETUP" $(hash_each "$DEVBOX_SETUP_INPUTS"))"
  have="$(cat "/home/dev/.devbox/setup/$DEVBOX_PROJECT.key" 2>/dev/null)"
  if [ -n "$DEVBOX_SETUP_INPUTS" ] && [ "$want" = "$have" ] && setup_outputs_exist; then
    echo "==> setup: skipped, $DEVBOX_SETUP_INPUTS unchanged since the last setup here"
    return 0
  fi
  rm -f "/home/dev/.devbox/setup/$DEVBOX_PROJECT.key"
  devbox_setup || return                          # the project's DEVBOX_SETUP, as today
  printf '%s\n' "$want" >"/home/dev/.devbox/setup/$DEVBOX_PROJECT.key"
}
```

`setup_outputs_exist` is true when `node_modules/` exists for a project with a
`package-lock.json`, and `.venv/` for one with a `uv.lock`, so a collected volume runs the setup.

### 6.7 The contracts between the parts

Each part of section 5.1 is built and tested alone, so these interfaces are fixed here.

**The parsed steps** (`devbox-steps-file`). `devbox_steps_load <file>` fills, after expansion:

| Variable | Holds |
|---|---|
| `STEP_NAMES` | the step names, an indexed array, in file order, an `each` line's modules in sorted order |
| `STEP_AFTER[name]` | the expanded `after` names, separated by one space |
| `STEP_INPUTS[name]` | the expanded `inputs` paths, separated by one newline; empty for every synced file |
| `STEP_RUNNER[name]`, `STEP_NARROW[name]`, `STEP_SELECT[name]`, `STEP_RERUN[name]` | the attribute, or empty |
| `STEP_CMD[name]` | the expanded command |
| `STEP_SOURCE[name]` | the expanded line as one canonical string, which the key hashes |

It returns 2 with `devbox verify: .devbox/steps line <n>: <rule>` on stderr for a broken file.
With no `.devbox/steps` and a `DEVBOX_VERIFY`, `devbox_steps_from_verify` fills the same
variables with one step named `verify`. With both, the file wins and one line says so.

**The plan** (`devbox-plan`). One line per step, fields separated by one tab, then the file lines:

```
step   <name>  run|carry|narrow|related  <key>  <runner or ->  <after names, comma-separated, or ->  <base64 of the command>
file   <name>  <path>
```

`file` lines name the failed files of a `narrow` step and the changed input files of a `related`
step. The base64 keeps a tab or a newline in a command out of the format. `devbox-steps` reads
this plan from the file `$DEVBOX_STEPS_PLAN`.

**The runner's output** (`devbox-steps`). Its stdout carries the steps' progress and, at the end,
one line per step: `devbox-steps: result <name> pass|fail|resumed|carried <seconds> <code>`. Its
exit is 0 when no step failed and 1 otherwise. Its logs go to
`$DEVBOX_STEPS_LOGS/<name>.log`. It appends ledger lines to `$DEVBOX_LEDGER` in the existing
format, and honours `DEVBOX_RESUME=1` by not starting a step whose last ledger record is `pass`.

**The record** (`devbox-record`). `devbox_record_dir` prints `<git common dir>/devbox/records`.
`devbox_record_write <run-id> <record text file> <manifest file>` writes both by rename and
prunes to 200 records. `devbox_record_find_pass <step> <key>` prints the run id of the newest
complete record with that step passed under that key. `devbox_record_last_of <step>` prints
`<run-id> <outcome> <code>` of that step's newest result in a complete record.
`devbox_record_last_pass_of <step>` prints the run id of its newest pass under any key.
`devbox_record_failed_files <run-id> <step>` and `devbox_record_open_files <run-id> <step>` print
paths, one per line.

**The cancel** (`devbox-cancel` and the host). The marker
`<private dir>/gates/<lane-1 slug>.gate` holds one line, `<pid> <pid identity> <run-id>
<target or ->`, written by rename. The verb is `cancel <slug> <machine-id> <run-id>`. The pool's
stop reason is the exact text `cancelled by a newer gate of this checkout`, and the client maps
pool exit 79 with that reason to exit 14.

**The setup key** (`devbox-config`). `devbox_setup_key` prints the sha256 of `DEVBOX_SETUP`
and of each `DEVBOX_SETUP_INPUTS` file's content, computed on the laptop. `devbox_hooks_script`
embeds it, and the workspace compares it with `/home/dev/.devbox/setup/<project>.key`.

## 7. The record

Plain text, one field per tab, so the client and the tests parse it with `awk`:

```
run       <run-id>
at        <epoch seconds>
client    <VERSION>
branch    <branch, or - when detached>
commit    <sha>
target    <target name, or local>
scope     full | partial
complete  1 | 0
step      <name>  <key>  pass | fail | carried  <seconds>  <code>  full | narrowed | related
file      <step>  <runner>  <path>  pass | fail
```

Beside each record lies `<run-id>.files`: the manifest of the synced files this run hashed, one
`<sha256>  <path>` line each, as `devbox_sync_manifest` prints it. Section 6.2 reads it to find
the input files that changed since a step's last pass. A record without its manifest still
carries, and never selects.

- The client writes it by rename, after the gate, from the plan and the fetched ledger.
- A record is `complete 1` when every planned step ended. A cancelled, stopped or killed gate
  leaves `complete 0`, and a carry never reads it.
- `--step` writes `scope partial`. Its passed steps carry later, because a key is a key, but the
  run itself never prints `devbox: green`.
- The tree is hashed again after the gate. When a file changed while the gate ran, the record
  is written `complete 0`, with the line `devbox verify: files changed while the gate ran, so
  this result does not carry`.
- The client keeps the 200 newest records of a git common dir and removes the rest.

## 8. The host half and the protocol

- **The `cancel` verb** is new in `server/bin/devbox-gate` and `server/libexec/gate-root`, with
  cases in `tests/test-gate-dispatch.sh`. A new verb keeps the protocol.
- **`devbox-steps`, the plan and the setup skip** travel in the hooks script, as the ledger tools
  do. The host gains no file and no key for them.
- **The ledger format does not change.** The host's `ledger` verb prints the file and parses
  nothing.
- **An older host** that refuses `cancel` with `unknown verb 'cancel'` gets one line from the
  newer client, and the newer gate runs on another lane: `devbox verify: <target> has no cancel
  verb; the older gate there runs to its end`.

## 9. The re-queue of a released grant (D9)

Built on branch `fix/requeue-prep-limit`, ahead of this spec:

- The first release before `go` prints the pool's line and `this run queues once more`, runs the
  cleanup of the EXIT trap (the joins, the probe directory, the run file) and starts
  `devbox-verify` again by `exec`, with its original arguments and `DEVBOX_PREP_RETRY=1`.
  Affinity already names the target that ran the sync and the setup, so the second try pays an
  incremental sync there.
- A second release exits 12, and 78 under strict, as before.
- `tests/test-late-binding.sh` D11 proves both: a run released twice exits 12 after two
  releases, and a run released once passes on its second try with exactly one `go`.

## 10. Releases and the version effect

**Release 1, a minor (3.3.0, protocol 3).** Everything in sections 3 to 9. `DEVBOX_VERIFY` still
works, as one step named `verify` with no runner, so a consumer that has not migrated runs as
before. `DEVBOX_LOCAL_GATE` defaults to `always`. The hosts need a deploy for `cancel`. No
consumer must bump.

**The migration.** Every consumer moves to 3.3.0 in one change of its own: it writes
`.devbox/steps` and the three keys, deletes the files of section 4.3, and points its scripts and
CI at `devbox verify`. The operator approves each consumer's change. The list of consumers and
the order lives in the operator's deployment directory, because this repository names no
consumer (`.claude/rules/publishing.md`).

**Release 2, a major (4.0.0, protocol 4), with release 2 of the resumable-gates spec.** It
removes `DEVBOX_VERIFY`; a config that sets it is refused with exit 2 and a line that names
`.devbox/steps`. `DEVBOX_LOCAL_GATE` defaults to `ci`. Every gate writes a ledger by
construction now, so the resumable-gates exit 13 costs a migrated consumer nothing. A consumer
change is required, so the protocol and the major move, every host is redeployed and every
consumer bumps its pin.

## 11. What this does not do

- **No landing.** A landing script stays the consumer's: it merges, runs `devbox verify`, and
  reads the exit code. Its probe of whether main is already red uses
  `devbox result --failed-files` and `devbox run`.
- **No import graph.** A step's `inputs` are paths the project writes. The client never reads an
  import graph, a monorepo tool's project graph or a vitest `related` answer.
- **No split of one step across targets.** The resumable-gates spec refused it, and this one
  keeps that.
- **No local-run guard for agents.** A hook that blocks a local test run is a Claude Code habit
  of each operator, not a client behaviour.
- **No change to `devbox run`**, except D9, which it shares.

## 12. Risks

- **A carried pass that the image would now fail.** The key covers the project and the config,
  and `DEVBOX_REQUIRES` is in the config, but a host redeploy with a new toolchain is not in the
  key. `--fresh` after a deploy, and a landing that passes `--fresh`, bound it.
- **Inputs that are too narrow** carry a step that a change did break. The default is every
  synced file, so narrowing is the project's explicit choice, and `--plan` shows each step's
  reason before a run.
- **A narrowed green misses a test the fix broke.** D6 is opt-in per step, demands an
  attributable failure, and adds every changed test file. `--fresh` removes it.
- **Parallel steps that share a resource,** such as the workspace Postgres. `after=` orders them,
  as the wrappers' own step order did.

## 13. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| D1 | `devbox verify` runs a consumer's whole gate with no consumer script between it and the client | a migrated fixture project with only `.devbox/` files passes `devbox verify` in a test | merged |
| D2 | a `.devbox/steps` file that breaks a rule of section 4.2 is refused by line number with exit 2, before any target is asked | `tests/test-steps-file.sh` feeds each broken shape and finds exit 2, the line number and no ssh call | merged |
| D3 | `devbox-steps` runs steps in parallel by `after=`, keeps one log per step and writes a ledger `step` line for each step | `tests/test-steps-runner.sh` runs a 4-step graph and reads the start order, the logs and the ledger | merged |
| D4 | a `runner=vitest` step and a `runner=pytest` step write `file` ledger lines with no change to the project's test configuration | a fixture with an untouched vitest config and an untouched pytest config writes file lines for both | merged |
| D5 | a step whose key matches a passed step of a complete record does not run, and a gate whose steps all carry exits 0 with no ssh call | `tests/test-plan-carry.sh` runs a gate twice and finds every step `carried` and no ssh call on the second run | merged |
| D5a | a change to one file runs only the steps whose inputs or shared inputs hold it | the same test edits one input of one step and finds that step alone `run` | merged |
| D6 | a `narrow=failed` step re-runs only its failed files and the changed test files, and only after an attributable failure | a test fails 2 files with code 1, then finds exactly those files passed to the runner; a crash with code 2 runs the step in full | merged |
| D7 | a second `devbox verify` of one worktree cancels the first, which exits 14 and says `cancelled by a newer gate` | `tests/test-cancel.sh` starts two gates and reads both outputs and codes | merged |
| D7a | a gate stopped by a SIGTERM from anything but a newer gate exits 143 and never claims a newer gate | the same test sends TERM from outside and finds 143 and `stopped by SIGTERM` | merged |
| D7b | the `cancel` verb stops only the grant of the named run id, slug and machine | `tests/test-gate-dispatch.sh` cases for each guard and a mismatch of each field | merged |
| D7c | `devbox run` is never cancelled by a gate of the same worktree | the cancel test runs a `devbox run` beside a new gate and finds it ends with its own code | merged |
| D8 | the setup is skipped when `DEVBOX_SETUP_INPUTS` and `DEVBOX_SETUP` are unchanged and the setup outputs exist, and runs otherwise | `tests/test-setup-inputs.sh` covers unchanged, changed, missing `node_modules/` and a failed setup that leaves no key | merged |
| D9 | a grant released once before `go` queues once more, and a second release exits 12 | `tests/test-late-binding.sh` D11 | merged |
| D12 | an `each=` line becomes one step per matching module, and a change inside one module runs only that module's steps of that line | `tests/test-steps-file.sh` expands a 3-module fixture; `tests/test-plan-carry.sh` edits one module's file and finds that module's step alone `run` | merged |
| D13 | `DEVBOX_RERUN` is `changed` by default; `full` runs every step; a flag beats the environment, which beats the config; `rerun=always` runs a step under both | `tests/test-plan-carry.sh` drives each level of the precedence and finds the plan it gives | merged |
| D14 | a `select=related` vitest step whose inputs changed since its last pass runs `vitest related --run` on exactly the changed input files | `tests/test-plan-carry.sh` finds the `related` plan with those files; `tests/test-steps-runner.sh` finds the rewritten command | merged |
| D14a | `vitest related --run` with the client's reporter and options runs only the tests that import a changed file, on a real vitest | MEASURED on a real vitest install; the spec records the version and the result | merged |
| A1 | the operator asked for module-level runs, 2026-11-14 | D12 | merged |
| A2 | the operator asked for one setting with a project default and a per-run override, 2026-11-14 | D13 | merged |
| A3 | the operator asked for vitest's own related tests and module level for pytest, 2026-11-14 | D14, D14a | merged |
| A4 | the operator asked for `changed` as the global default, 2026-11-14 | D13 | merged |
| D10 | each gate writes one record of section 7 by rename, and `devbox result` prints it | `tests/test-record.sh` reads the record of a passed, a failed, a cancelled and a partial gate | merged |
| D10a | a file changed during the gate makes the record `complete 0`, and nothing carries from it | the record test edits a file mid-gate | merged |
| D11 | with no `.devbox.env` and `DEVBOX_LOCAL_GATE=ci`, `devbox verify` exits 2 unless `CI` is set or `--local` is given | a test of all three cases | merged |
| R1 | `devbox verify --plan` prints each step's plan and reason, and runs nothing | a test reads the plan lines and finds no ssh call | merged |
| R2 | `devbox verify --step` writes a partial record and never prints `devbox: green` | a test runs one step and reads the record and the last line | merged |
| R3 | `devbox verify --local` runs the same steps with the same runner and record as a remote gate | a test runs one fixture both ways and compares the records but for target and timing | merged |
| R4 | an older host without `cancel` gets one line and the newer gate still runs | a test with a host stub that refuses the verb | merged |
| R5 | the worktree of a Node consumer under `.claude/worktrees/` finds the main checkout's client through `npm run` | MEASURED in a real worktree with no `node_modules/` of its own; the spec records the result | merged |
| R6 | `README.md` and `packaging/client/README.md` document `.devbox/steps`, the three keys, `devbox result`, `devbox cancel` and exit 14 | read both | released |
| R7 | the `AGENTS.md` layout table names every new file of section 5.1, and the definition of done covers `client/share/steps/devbox-steps` | read the table and the shellcheck command | merged |
| R8 | `tools/export-client.sh` ships `client/share/steps/` and the new libexec files | export into a scratch directory and list it | released |
| R9 | release 1 is a minor that keeps protocol 3, and the hosts are redeployed for `cancel` | `VERSION` reads 3.3.0, `DEVBOX_PROTOCOL_VERSION` reads 3, `devbox doctor` from a consumer lists the verb | deployed |
| R10 | every consumer on the operator's list runs its gate through `devbox verify` alone, with its wrapper files deleted | for each consumer, its `npm run verify` or `make verify` is `devbox verify`, and a real gate passes | proven |
| R11 | release 2 refuses `DEVBOX_VERIFY` with exit 2, defaults `DEVBOX_LOCAL_GATE` to `ci`, and moves protocol 4 and the major | a test of the refusal; `VERSION` 4.0.0; `tests/test-version-agreement.sh` | released |
