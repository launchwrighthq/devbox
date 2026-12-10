# Gate fixes for 4.0.1: a true resume, fewer false partials, a seed that keeps its grant

Date: 2026-11-15
Status: design
Subject: eight defects that real gates of several consumers found on 2026-11-15, fixed in one
patch release that keeps protocol 4

## 1. Why

On 2026-11-15 one real gate ran in each of several consumers, on client 3.5.0 against hosts on
3.5.0, to prove row R6 of `docs/specs/2026-11-14-learned-selection-design.md`. No consumer
proved it. Each gate found a defect of devbox, besides the consumers' own flaky tests. The
operator asked for every defect below to be fixed (2026-11-15: "Fix it", "fix all too").

MEASURED 2026-11-15:

- A gate's vitest step failed 2 files, the watchdog stopped the gate at its wall-clock limit,
  and the client's resume printed `devbox: green`. The record holds the step `pass` and the
  two files `fail`.
- After a docs-only edit, consumers' plans selected a share of their test files with the
  reason `partial` or `no trace`.
  None of those files read the edited file.
- A seed of a workspace of a few GiB took most of the hold window on a host whose disk was busy. The sync and
  setup then passed the 900 s hold window, the pool released the grant, and the run queued
  again and prepared from the start on another host.

## 2. The defects and the decision

### 2.1 D1. A resume names the failed files of another branch (client)

A stopped gate resumes from its ledger. For a runner step it narrows the files to run by the
failed files of `devbox_record_newest`, which falls back to the newest record of ANY branch
(`client/libexec/devbox-record`, `devbox_record_newest`). When every file on that list has
passed in this gate's ledger, the list is empty, the step gets `RESUMED_ALL`
(`client/share/steps/devbox-steps`, around `RESUMED_ALL`), and it is recorded `pass` without
running the files that failed in this gate.

Decision: a resume reads the files still owed from this gate's own ledger alone: every file the
ledger names `fail` or `open`, and every file of the step it never started. A step whose ledger
holds a failed file is never `RESUMED_ALL`. A narrow of a fresh gate (not a resume) reads the
newest complete record of this branch alone. Found during the build: the plan read the newest
complete record of any branch, so a fresh narrow could run another branch's failed files and
read green without this branch's own. A branch with no complete record runs the step in full,
and the plan names why. `devbox result` keeps its fallback to any branch, because it only
reports. The verdict of a record whose step is `pass` while a file of that step is `fail` is
`red`, whatever produced it, so no record can again read green over a failed file.

### 2.2 D2. One partial file keys its step on every synced file (client)

`devbox_map_step_inputs` (`client/libexec/devbox-map`) exits 1 when any file of the step is
partial, and the step key then covers every synced file. A docs-only edit changes that key, and
every partial file is selected.

Decision: the step key is the union of the learned reads of its files, partial ones included. A
partial file is selected when its step key changed, by section 5.4 of the learned-selection spec
("whenever any file its step read changed"), never on a file no test of the step read. A step
whose trace is missing or cut short keeps the every-file key, because then its reads are not
known at all.

### 2.3 D3. False partials (client)

- `execSync("git rev-parse --short HEAD")` reaches the hook as `/bin/sh -c "git rev-parse ..."`.
  `sh` is on the interpreter list, so the file is partial, although section 5.4 exempts the same
  command run directly. Decision: the hook and the strace rule unwrap `sh -c`, `bash -c` and
  `/bin/sh -c` with one command string and no shell syntax (`;`, `&&`, `|`, `$(`, backquote, a
  redirection) and judge the inner command by section 5.4. A command string with shell syntax
  stays partial.
- esbuild's `transform` starts its service binary under `node_modules/`. Decision, revised
  during the build: such a binary stays partial. The same service runs `build()`, which reads
  the repository's entry files inside the binary, where the hook cannot see them, so an
  exemption would make a test file complete with reads missing. A wrong attribution skips a
  test that must run, and a partial only runs one that need not.
- A test that runs git records reads of `.git-common/refs/...` and `.git-common/worktrees/...`.
  Decision: every trace drops `.git/` and `.git-common/` paths, in the hook, the strace parse and
  the map merge, so a commit never selects a test.

### 2.4 D4. Files a resumed gate passed lose their trace (client)

After a resume, the map writes the files that passed in the resumed part with the pass run `-`,
so the next plan reads them `no trace` and runs them. Decision: the map merge of a resumed gate
stamps each file that passed, in either part, with the gate's run id and keeps its learned
reads. A file whose trace was lost with the stopped part keeps its earlier reads and is stamped,
because it passed.

### 2.5 D5. A slow seed loses the grant (host)

The hold window (`DEVBOX_HOLD_PREP_SECONDS`, 900 s by default, `server/bin/devbox-pool`) counts
the seed, the sync and the setup. Decision, both:

1. The window does not count the seed. The seed verb marks its start and end where the held
   run reads them, and the run's deadline moves by the seed's duration. A seed is bounded on its
   own: a copy that runs past `DEVBOX_SEED_MAX_SECONDS` (600 s by default, 0 is no limit) is
   stopped and undone by its journal, and answers `seed cold slow`.
2. A seed does not start while the host's io `full` avg10 is at or above
   `DEVBOX_ADMIT_IO_PRESSURE`, and answers `seed cold disk-busy`.

### 2.6 D6. Noise on the terminal (client, and one host line)

- bash prints `line N: <pid> Killed ... ssh ...` when the client kills the joins that lost.
  Decision: the joins are disowned, or reaped in a way that prints nothing, so no job line
  reaches the terminal.
- `ensure-workspace` prints the new container's id and the output of `psql`
  (`pg_advisory_xact_lock`, `(1 row)`, a role NOTICE). Decision: the host verb sends both to
  /dev/null or to its log, and prints only its own lines. A failure still prints its cause.

### 2.7 D7. A wrong reason in the verdict (client)

A gate whose synced files changed while it ran printed `devbox verify: files changed while the
gate ran, so this result does not carry`, then `devbox: incomplete (run ... did not end every
step ...)`, although every step ended. Decision: the record keeps why it does not carry, and the
verdict line names that reason: `files changed while it ran`, `a step did not end`, or the stop.

### 2.8 D8. `devbox result --log` cuts a step's log (client)

The splitter starts a new step at any line that begins with `== <step>: `. A step's own output
can hold such a line, and the last step's log also carries the runner's `devbox-steps: trace`
chunks. Decision: the step logs in the record's `.log` are delimited by a marker no command
prints (a header line with the run id), and `--log` drops every `devbox-steps:` transport line.

### 2.9 D9. Setup runs in full after a seed (client and host)

On most consumers whose gates reported it, setup ran in full after `seed: copied`,
although their lock files equal the source's. Decision: find why the copied setup key does not
match (the key's inputs, its path, or the seed's leaving it out), and fix it so a seeded
workspace with the source's lock files skips setup. If the key cannot match by design, the spec
says why, and the seed answers why setup will run.

**Found during the build.** The seed copies the key and the outputs correctly, and a seeded
workspace with equal inputs skips (`tests/test-seed.sh`, D9). The key covers `DEVBOX_SETUP`,
every `DEVBOX_SETUP_INPUTS` file and the list's order, so a setup script, setup text or input
list changed after the source's last setup runs the setup by design. Each consumer that ran in
full had committed such a change that day. The setup now prints `==> setup: runs, <reason>`
naming the changed input, and the key file keeps the lines its key hashes.

Two silent skips were found beside it:

- A setup that runs with no inputs, as `devbox probe` sends it, left the old key file, so a
  workspace kept a key that no longer described its dependencies and could seed a new one that
  skipped setup. Decision: such a setup removes the key file (row D9a).
- A seed copies `/home/dev` alone, so a package a setup installed into the system, such as an
  `apt-get install`, is missing in a seeded container whose setup is skipped. A container that
  is created again after an image build has the same gap. Not fixed: a system package belongs in
  the image (`DEVBOX_REQUIRES` and the image features), and the READMEs say so.

## 3. Halves and version

D1 to D4 and D6 to D8 change the client. D5 and the `ensure-workspace` part of D6 change the
host. D9 is found where it lies. No output either half reads changes format, no verb changes its
words, and `seed cold slow` and `seed cold disk-busy` are new reasons of an answer whose client
prints any reason it gets, so `DEVBOX_PROTOCOL_VERSION` stays 4. The release is 4.0.1. Consumers
move their pin by choice. The hosts are redeployed for D5 and D6.

## 4. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| D1 | a resumed gate reruns every file that failed or was open in its own ledger, and never reads another branch's record to decide what it owes | a test stops a gate whose step failed two files, puts a newer record of another branch with other failed files, resumes, and finds the two files run and the step red | merged |
| D1b | a fresh gate narrows only by this branch's newest complete record, and runs a step in full when this branch has none | a test with a newer record of another branch and none of this branch finds the step run in full | merged |
| D1a | no record reads green while a file of a passed step is failed | a test of the verdict over a hand-written record with `step pass` and `file fail` | merged |
| D2 | a docs-only change no test read selects no partial file, while a change to a file a partial file read selects it | a fixture map with one partial file: an unread edit carries, a read edit selects it | merged |
| D2a | a step with a missing or cut-short trace keeps the every-file key | the existing tests of a missing trace still pass | merged |
| D3 | `sh -c "git rev-parse ..."` marks nothing partial, `sh -c "a; b"` stays partial | hook and strace-rule tests | merged |
| D3a | a binary under `node_modules/` or `.venv/` keeps its test file partial, because its reads are not traced | a hook test with a fake binary under `node_modules/` | merged |
| D3b | no trace or map holds a path under `.git/` or `.git-common/` | a hook, strace and map test with git reads | merged |
| D4 | a file that passed in a resumed gate keeps its learned reads and the gate's run id in the map | a test resumes a gate and reads the map: no `-` pass run for a passed file | merged |
| D5 | the hold window does not count a seed, and a seed stops at `DEVBOX_SEED_MAX_SECONDS` with its target undone | pool and runner tests with a slow fake copy | merged |
| D5a | a seed does not start while io pressure is at its admission limit | a runner test with a fake `/proc/pressure/io` | merged |
| D6 | no `Killed` job line, container id or psql output reaches the terminal of a gate | client and runner tests read the terminal output | merged |
| D7 | the verdict names the true reason a record does not carry | a record test per reason | merged |
| D8 | `devbox result --log <step>` prints the whole log of that step even when it holds a line starting `== `, and no transport line | a result test with such a line and trace chunks | merged |
| D9 | a seeded workspace whose lock files equal the source's skips setup, or the spec records why it cannot | a test seeds a workspace and runs the hooks script's setup check | merged |
| D9a | a setup that runs with no inputs removes the workspace's setup key, so no stale key is skipped on or seeded from | a test runs such a setup over a workspace with a key and finds no key file | merged |
| R1 | `README.md` and `packaging/client/README.md` name the new seed answers, `DEVBOX_SEED_MAX_SECONDS` and the resume rule | a reviewer reads them | merged |
| R2 | `server/install.sh` records `DEVBOX_SEED_MAX_SECONDS` | the install admission test reads it | merged |
| R3 | 4.0.1 is released, the hosts run it, and `devbox doctor` passes from a consumer | the tags and a doctor run | proven |
