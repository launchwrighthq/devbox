# Readable red gates, and no git history in a workspace

Date: 2026-12-23
Status: approved (by the operator on 2026-12-23, who asked to build all three fixes and to release)
Subject: a skipped test file no longer hides the failed files of a red step, a red verdict names its failed files, and the sync sends no git objects unless a project asks for the current commit

## 1. What a project reported

A project lands every branch through `devbox verify`. Three behaviours made its red gates
unreadable, or blocked them, on 2026-12-22.

1. The failures line of a red test step read `"attributable": false` with no file in most red
   gates of a week. The record held the failed file, but a landing script could not name it.
2. A red verdict said `test failed: 2 files` and named neither file.
3. The first gate of a new worktree sent the repository's whole git history, many GB, over a
   home connection. One such sync ran for tens of minutes and was stopped. Another ended in
   rsync exit 255 after some minutes.

## 2. Causes

### 2.1 A skipped module stays `start`

The vitest recorder writes `start` when a test file begins, and its end line when the last run
of it ends. A file whose every test skips ends with no outcome, and the recorder writes its
`skip` line to the step's own ledger only, never to the gate ledger. The record therefore reads
the file as `open`, and `devbox_record_failures` marks a step attributable only when no file of
it is open. One file that skips every test unless a database is configured hid every real
failure of its step. The same file read as running at each stop of a resumed gate, so two stops
named it as a possible hang.

The pytest plugin is not affected: a module whose tests all skip ends `pass`.

### 2.2 The verdict counts and does not name

`devbox_record_summary` counts the failed files of each step. Only `devbox result
--failed-files` names them.

### 2.3 The workspace receives every git object

The sync sends git's own entries of the git dir, `objects/` among them, so a workspace holds the
whole history. A survey of the projects that use devbox found that their tests use the project's own git for
three things:

| Use | Needs |
|---|---|
| `git ls-files`, the tracked files, in layout and coverage guards | the index alone |
| `git rev-parse HEAD`, a build stamp | the ref alone |
| the tree of HEAD, `git rev-parse HEAD:<dir>`, for a deploy test that builds from a commit | the objects of the current commit |
| every commit's author and trailers, a migration against `origin/main`, an old file version | history; these tests are removed from the projects, because they check commits and not code |

No test needs history once those checks move to the land step. One project needs the current
commit. A pack of one commit and its tree measured about a sixth of that project's history,
on 2026-12-23.

## 3. Design

### 3.1 The skip line (laptop)

`FileRecorder.end` writes `file <runner> <path> skip <seconds>` to the gate ledger when a file
ends with no outcome and no run of it is still open, as it writes the step ledger's `skip` line
now. Every reader already treats a state other than `pass` as not passed, so a resume runs the
file again. `steps_file_lines` keeps only `open`, `pass` and `fail`, so the record has no line
for a skipped file, and `ledger_units` no longer reads it as running.

### 3.2 The failed files under a red verdict (laptop)

`devbox_record_summary` prints `failed <step> <path> <seconds>s` for each `file` line in state
`fail`, before the verdict line, as it prints `flaky` lines now. `devbox verify` prints those
lines with the `devbox: ` prefix, whether or not the step is attributable.

### 3.3 Git objects (laptop)

A new key of `.devbox/config.env`, `DEVBOX_GIT_OBJECTS`, read from the committed file alone:

| Value | The workspace's git |
|---|---|
| `none`, the default | `HEAD`, `config`, `config.worktree`, `packed-refs`, `shallow`, `refs/`, `reftable/`, `info/`, `modules/` without any `objects/`, the index, and the worktree's own folder. `git ls-files` and `git rev-parse HEAD` work; a command that reads an object fails. |
| `head` | the same, and one pack of the current commit and its whole tree. `git status`, `git diff`, `git archive HEAD` and `git rev-parse HEAD:<dir>` work; `git log` past the current commit fails. |

Any other value is refused with exit 2. There is no value for the whole history.

Both routes hide `objects/` and every `modules/**/objects/` from the sender, so `--delete` removes
the copy an older client sent. Under `head`, the client builds the pack once per HEAD in
`<git common dir>/devbox/git-objects/<worktree>/`, `main` for a main checkout, with `git
pack-objects` over `git rev-list --objects -1 HEAD`, written by rename, and removes the pack of
the previous HEAD. A second push without `--delete` sends that folder to the git dir of the
workspace. The first push protects that one pack by name, so it is sent once per HEAD.

### 3.4 The transfer (laptop)

Every rsync of the sync passes `--partial`, so a transfer that stops keeps the part of a large
file it sent, and the next sync sends the rest. A sync on a terminal adds `--info=progress2`, one
line of the bytes sent, the rate and the time left. A sync whose rsync exits 255 prints one line
that says the connection to the target was lost during the sync, with the target's name.

### 3.5 Version effect

Every change is in the client. No verb, answer or library output changes, so the protocol stays
4. A project that relied on history in its workspace fails where it reads it, so the release is
a minor, 4.16.0, and its notes name the key. No host needs a redeploy.

The seed from a busy sibling, the third request's other proposal, is not built: with no history,
the first sync of a worktree sends the tree alone.

## 4. Exclusions

- No value sends the whole history, and no value sends the commits back to the merge base with
  `origin/main`. No project needs one once the history tests leave the projects.
- No seed of git objects on the host, and no shared object store.

## 5. Decisions

| ID | Decision | Why | Rejected |
|---|---|---|---|
| D1 | No git objects by default | the surveyed tests need the index and HEAD alone | sending history by default, which cost one project many GB per new worktree |
| D2 | `head` as the one opt-in | one project builds a deploy from the tree of HEAD | a value for the merge base, which no test needs |
| D3 | A pack per HEAD, sent by a second push | the gate account takes only the tree and the common dir as destinations | writing the pack into the laptop's own git dir, where `git gc` could make it the only copy of an object |

## 6. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| R1 | A vitest test file that ends with no outcome writes a `skip` end line to the gate ledger, and the record has no line for it | a recorder test ends a module as skipped and reads the gate ledger; a verify test with a skipped and a failed file reads the record | merged |
| R2 | A red step whose files ended, skipped ones among them, is attributable and names its failed files | a test of `devbox_record_failures` on a record built from such a ledger | merged |
| R3 | A resume runs a skipped file again, and a skipped file is never named as running at both stops | a test of the resume list and of `ledger_hang_check` | merged |
| R4 | A red verdict prints one line per failed test file, its step, path and seconds, before the verdict line | a test of `devbox_record_summary` and of the verify output | merged |
| R5 | By default no git object reaches a workspace on either route, a submodule's objects included, and the next sync removes an older copy; `git ls-files` and `git rev-parse HEAD` work there | a real rsync test of both routes | merged |
| R6 | `DEVBOX_GIT_OBJECTS=head` sends one pack of the current commit, `git status` and `git rev-parse HEAD:<dir>` work in the copy, a new HEAD replaces the pack, an unchanged HEAD builds none | a real rsync test of both routes | merged |
| R7 | `DEVBOX_GIT_OBJECTS` takes `none` or `head` from `.devbox/config.env` alone, and any other value exits 2 | a config test | merged |
| R8 | The sync keeps a partly sent file, shows progress on a terminal only, and names a lost connection on rsync exit 255 | a test of the rsync arguments and of the exit 255 line | merged |
| R9 | The manuals and the layout table describe the key, the skip line and the verdict lines | read `docs/reference.md`, `docs/architecture.md`, `packaging/client/README.md` and `AGENTS.md` | merged |
| R10 | The gate passes | both commands of "Definition of done" | merged |
| R11 | Release 4.16.0 ships it | the client tag and `v4` name the release commit | released |
