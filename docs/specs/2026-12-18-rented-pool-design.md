# One rental path: project rentals wired into `.devbox.env`

Date: 2026-12-18
Status: implemented - 12 rows done, audited at main 0c3cbc15c, released in v4.13.0
Subject: `devbox rent up` is the only way to rent; every VM rental belongs to the project, sits
in `.devbox.env` as a target that all its checkouts share, carries the project in its name and
tags, and `devbox verify` never rents

## 1. Scope and current behavior

### 1.1 What the user asked

The operator asked for two changes to the rentals. The client writes a rented VM into
`.devbox.env`, and a rental serves more than the checkout that made it, for every provider.
A gate then spreads its runs over the rented VMs as over deployed targets.

The operator answered the first draft's questions on the same day: "State should be stored in
.devbox folder .gitignored I think ? 1. yes devbox rent up 2. Yes only idle deletion by default
3. Also server should be tagged, and not named after laptop but after project maybe 4. We
should redo our current implementation so there are no 2 implemntations".

The operator corrected the second draft on 2026-12-18: "No it never rents, devbox rent up by
agent or human does", and "remove same names nobody using it: devbox hetzner, devbox
digitalocean". Then the operator approved the spec by starting `/lw-goal-spec`.

### 1.2 Current implementation (local `main` `ec512e4`)

- **One rental per worktree.** `rented_select` in `client/libexec/devbox-rented` keeps the record,
  `server.json`, and the rental's gate password in the worktree's private git dir,
  `<git dir>/devbox-<provider>`. A second worktree of the same project rents a second VM.
- **Used only as a rental.** A rented VM is reached through `DEVBOX_RENT` (selection rule 4,
  `docs/targets.md` section 4) or `--target <provider>`. It never joins rules 1 to 3, so a gate
  never spreads its runs over two VMs.
- **The VM can already serve many checkouts.** It runs the full server half: the pool, the lanes,
  one workspace per checkout slug. Only the laptop side keeps it to one worktree.
- **Named after the laptop.** `rented_name` builds `<prefix>-<machine label>-<machine hash>-<random>`.
  Hetzner labels a server `devbox=rented`; DigitalOcean tags a droplet `devbox:rented` and
  `devbox-owner:<owner>`. Neither names the project.
- **A password per VM.** Each VM has its own gate password, because the fleet's
  `DEVBOX_GATE_PASSWORD` never goes to a provider (`docs/rented-targets.md` section 5.1). The
  transport takes a password per target (`devbox_gate_target` argument 4). `.devbox.env` has no
  key for it: `DEVBOX_ENV_TARGET_RE` in `client/libexec/devbox-config` takes
  `DEVBOX_TARGET_<NAME>` and `DEVBOX_TARGET_<NAME>_HOSTKEY` only.
- **`.devbox.env` is already the project's.** `devbox_env_find` gives a linked worktree the main
  checkout's file, beside the git common dir.
- **Idle deletion on the VM.** `server/bin/devbox-rented-idle` deletes the VM after its idle time
  with no gate: 2 hours by default, 8 hours at most.
- **A writer for `.devbox.env`.** `infra/devbox-env` writes target lines into a consumer's
  `.devbox.env` by rename at mode 0600, and prints key names only.
- **The sync sends gitignored files.** `devbox_sync_filters` in `client/libexec/devbox-sync`
  excludes named paths only. It excludes `devbox-runpod/` and `devbox-hetzner/`, and misses
  `devbox-digitalocean/` (section 2.8).

### 1.3 Related specs

- `docs/specs/2026-12-11-rented-providers-design.md`: the core and the three adapters. This spec
  changes where a VM rental's state lives, how it is named and how a gate reaches it. The boot of
  the VM does not change.

### 1.4 Exclusions

- RunPod stays a rental of one checkout. A pod is the workspace itself and runs no server half
  (`docs/rented-targets.md` section 1), so it cannot serve two checkouts. `devbox rent up runpod`
  makes this checkout's pod, and its record moves to the state folder of section 2.3, keyed by
  the checkout's lane-1 slug. `devbox verify` uses a ready pod of this checkout and never makes
  one (D2). `devbox runpod up|status|down` stays as another name of `devbox rent` for RunPod,
  with no code of its own, because the operator named only the two VM commands for removal.
- No rental shared between laptops or people. One laptop owns the rentals it created.
- No image streamed from the laptop (D8).
- No hard lifetime by default (D5).

## 2. Proposed behavior

### 2.1 Decisions

| ID | Decision | Why | Rejected |
|---|---|---|---|
| D1 | `devbox rent up <provider> [--count N]` rents VMs for the project, for every `vm` provider | one command for Hetzner, DigitalOcean and a later adapter, over the core that exists | a script per provider outside the client |
| D2 | `devbox verify` never rents. A person or an agent runs `devbox rent up`; `DEVBOX_RENT` and selection rule 4 go, and the per-worktree rental with them | the operator's correction; one implementation, as the operator asked | renting from the gate, which the second draft proposed |
| D10 | `devbox hetzner` and `devbox digitalocean` are removed | the operator: nobody uses them, and `devbox rent` does the same | keeping them as other names |
| D3 | The state of every rental lives in `.devbox/rented/` of the project's main checkout, ignored by git and by the sync | the operator's choice of folder; the main checkout makes it the project's, as `.devbox.env` is | the worktree's git dir, which ties a rental to one checkout |
| D4 | Each VM is a target in `.devbox.env`, with a new key `DEVBOX_TARGET_<NAME>_PASSWORD` | the gate then spreads over the VMs by selection rules 1 to 3; each VM keeps its own password, and the fleet password never goes to a provider | a second target list that a reader of `.devbox.env` would not see |
| D5 | A VM deletes itself when idle, as now; `--hours` adds a ceiling only when given | the operator chose idle deletion alone as the default | a timer on the laptop, which stops when the laptop sleeps |
| D6 | A VM is named after the project and tagged with the project and the owner | the operator asked for it; a provider's console then shows whose and which project's VM it is | the laptop's label in the name |
| D7 | The lines of a VM leave `.devbox.env` when `down` deletes it, or when a gate finds it unreachable and the provider reads it gone | stale lines make every gate probe a dead address | leaving the lines to the developer |
| D8 | The VM installs the release image by digest, as now | the image carries every feature, and a project's setup runs once per workspace and stays warm while the VM lives | streaming an image from the laptop: hours of upload, and an image no digest pins |
| D9 | Every checkout that uses a VM must pin the client major that rented it | the VM runs the server half of that client's release, and the handshake refuses another protocol | one VM per major |

### 2.2 The commands (D1, D2, D10)

```
devbox rent up <provider> [--count N] [--into <checkout>]... [--hours H]
devbox rent status
devbox rent down [<target>... | --all]
```

`<provider>` is `hetzner`, `digitalocean` or `runpod`. For `runpod`, `up` makes this checkout's
pod, refuses `--count` above 1 and `--into` with exit 2, and writes no `.devbox.env` line.

- `up` reads the provider's token, type list and location from `.devbox.env`, creates the N VMs
  in parallel, waits for each one, and writes it as a target. A VM that fails its boot deletes
  itself, as now. `up` names it and keeps the ready ones. When none became ready, `up` exits
  with the code all the VMs failed with when they share one, such as 3 for a failed boot, and
  1 otherwise.
- `--into` also writes the targets into another project's `.devbox.env`. The records stay in
  the project that rented.
- `status` lists the project's rentals and their state from one GET per provider.
- `down` deletes, confirms each delete with a not-found read, and removes the lines.
- `devbox hetzner` and `devbox digitalocean` are gone. `devbox <word>` for either names
  `devbox rent` in its usage error.
- The project's rental lock, `.devbox/rented/lock`, holds while `up` picks names and while any
  command writes a record or a `.devbox.env` file, so two runs at once cannot pick one name.

**`devbox verify` (D2).** It never creates a rental. A rented VM is a target in `.devbox.env`,
reached by selection rules 1 to 3 like a deployed target, with its own password. A ready pod of
this checkout is the new rule 4, after every eligible deployed or rented target. `--target
runpod` with no ready pod exits 2 and names `devbox rent up runpod`. `--target hetzner` and
`--target digitalocean` are unknown targets. A `.devbox.env` that still sets `DEVBOX_RENT` is
refused with exit 2 and the repair: remove the key, and run `devbox rent up <provider>`.

### 2.3 Where the state lives (D3)

`<main checkout>/.devbox/rented/`, found the way `devbox_env_find` finds `.devbox.env`:

```
.devbox/rented/.gitignore           *  (written by the client, so git ignores the folder
                                       even when the project's .gitignore does not name it)
.devbox/rented/lock                 the project's rental lock
.devbox/rented/<target>/record.json one VM: provider, id, name, address, pin, owner,
                                       created, the .devbox.env files that name it; the
                                       folder holds the create-time files until the VM is
                                       ready, then the record alone
.devbox/rented/runpod-<slug>/       one checkout's pod, as the pod record holds now
```

Mode 0700 for the folder and 0600 for each file. The gate password is not in the record: the
`.devbox.env` line is its one copy (D4). The sync gains the rule `-p /.devbox/rented/`, because
the sync sends gitignored files (section 1.2).

### 2.4 The lines in `.devbox.env` (D4)

For a VM named `do1`, the writer of `infra/devbox-env`, moved where both can source it, writes:

```
DEVBOX_TARGETS=<the names already there>,do1
DEVBOX_TARGET_DO1=203.0.113.7
DEVBOX_TARGET_DO1_HOSTKEY=SHA256:<43 characters>
DEVBOX_TARGET_DO1_PASSWORD=<this VM's password>
```

It writes by rename at mode 0600 and prints key names only. A target with `_PASSWORD` needs no
`DEVBOX_GATE_PASSWORD`. The value reaches `devbox-askpass` through the environment of ssh, as
the other passwords do, and never an argv. A target name is the provider's short word and the
lowest free number, `do1` or `hz1`, because a target name holds `[a-z0-9]` only.

### 2.5 Names and tags (D6)

| | Hetzner | DigitalOcean |
|---|---|---|
| Name | `devbox-<project>-<target>-<4 hex>` | the same |
| Tags | labels `devbox=rented`, `devbox-project=<project>`, `devbox-owner=<10 hex>` | tags `devbox:rented`, `devbox-project:<project>`, `devbox-owner:<10 hex>` |

`<project>` is `DEVBOX_PROJECT` of the committed config, which `require_safe_name` already
checks. `<10 hex>` is the hash of the machine id that names a rental now, so the owner test
keeps working with no laptop name in it. `<p>_owned` tests the tags, not the name.

### 2.6 The lifetime (D5, D7)

Idle deletion on the VM stays the end of a rental: 2 hours with no gate by default. `--hours`
writes one user-data field, `max-until`, which the watcher reads on each pass, and the VM deletes
itself then even when busy. A VM deleted on the VM leaves its lines in `.devbox.env`. The next
gate that finds such a target unreachable reads the provider once. When the provider reads the
VM gone, the gate removes the lines and the record, and says so in one line. The host-key pin
refuses a new VM at the old address in between, so a stale line never sends a password.

### 2.7 Migration from the per-worktree rental (D2)

A per-worktree record from an older client, `<git dir>/devbox-<provider>/server.json`, is never
reused. `devbox rent status` lists it as `legacy`, and `devbox rent down --all` deletes its VM.
Its VM deletes itself when idle in any case. The code that wrote those records goes.
`DEVBOX_RENT` becomes a removed key with the repair of section 2.2.

### 2.8 The DigitalOcean record reaches the workspace

`devbox_sync_filters` excludes `devbox-runpod/` and `devbox-hetzner/`, and the common-dir push of
a linked worktree excludes the same two. Neither excludes `devbox-digitalocean/`, which holds the
droplet's `gate-password` file. On 2026-12-18 an rsync with the sync's own filters over fake files
sent `.git/devbox-digitalocean/` and `worktrees/<name>/devbox-digitalocean/` both. A checkout with
a droplet rental therefore copies that droplet's gate password into every workspace it syncs to,
deployed hosts included, where any test code can read it. This spec moves the records out of the
git dir. The two exclude lists need the third folder before that, in a patch release.

### 2.9 Compared with the rental of 4.12.0

| | `devbox digitalocean up` in 4.12.0 | `devbox rent up` |
|---|---|---|
| How many | one VM per worktree | N in one call |
| Started by | `devbox verify` | a person or an agent |
| Shared by | one worktree | every checkout of the project, and `--into` |
| Ends | idle, on the VM | idle on the VM; `--hours` when given |
| Wired | no | targets in `.devbox.env` |
| Named | after the laptop | after the project, with project and owner tags |
| Providers | Hetzner, DigitalOcean, RunPod | every `vm` provider |

The default DigitalOcean region was `fra1` up to 4.11.0. Since 4.11.1 it is `lon1`, because
`fra1` offered neither `c-8` nor `c-16` and refused every create with 422.

## 3. Delivery and validation

### 3.1 Migration and configuration

- `client/libexec/devbox-config`: the key `DEVBOX_TARGET_<NAME>_PASSWORD`, and the lookup of
  `.devbox/rented/` beside `devbox_env_find`.
- `client/libexec/devbox-rented`: the state folder, the lock, the parallel create, the names
  and tags, and the removal of the per-worktree record path. A new `client/libexec/devbox-rent`
  holds the commands. `devbox-hetzner` and `devbox-digitalocean` are deleted, and
  `devbox-runpod` keeps the pod gate and calls `devbox rent` for `up`, `status` and `down`.
- The adapters: the tags in the create body and in `<p>_owned`, and `<p>_short`, the word of a
  target name.
- `client/libexec/devbox-verify` and `client/libexec/devbox-targets`: no rental is created; the
  VM rental paths go; a ready pod is rule 4; stale lines are removed.
- `client/libexec/devbox-sync`: `-p /.devbox/rented/`.
- `server/bin/devbox-vm-runtime` and `server/bin/devbox-rented-idle`: `max-until`. Both travel
  in the user data, so no deployed host changes.
- No protocol change. `VERSION` moves by a minor.

### 3.2 Documentation

`docs/rented-targets.md` (sections 1, 2 and 5.5), `docs/targets.md` (rule 4),
`docs/reference.md` (the commands, the key, the exit codes), `packaging/client/README.md` and the
`AGENTS.md` layout table.

### 3.3 Synthetic checks

Tests with stub provider APIs: the parallel create, one failed boot among three, the lines written
into two projects, a name clash refused, two `up` runs at once under the lock, the record
outliving the worktree that rented, `down` and a dead VM that remove the lines, the names and
tags, a legacy record listed, RunPod kept per checkout, a gate that rents nothing,
`DEVBOX_RENT` refused, and the sync that sends no file of `.devbox/rented/`.

### 3.4 Live qualification

`devbox rent up digitalocean --count 3`, gates from two worktrees and from a second project wired
with `--into`, spread over the three VMs; then `devbox rent down --all`, and the provider's API
listing no rental. Then `devbox rent up hetzner`, one gate on it, and the VM deleting itself
when idle with its lines removed by the next `devbox rent status`.

### 3.5 Risks

- **Account limits.** DigitalOcean and Hetzner cap the servers of an account. A refused create
  names the limit, and `up` keeps the VMs it made.
- **A password in several files.** Each wired `.devbox.env` holds the VM's password at mode
  0600. It opens that VM only, and dies with it.
- **A main checkout that is gone.** A project whose main checkout was deleted has no state
  folder. The rentals then end by idle deletion.

### 3.6 Open questions

None. The operator answered Q1 of the second draft with D2: the gate never rents.

## 4. Amendments

- A1, 2026-12-18: the state lives in the `.devbox` folder, ignored by git ("State should be stored
  in .devbox folder .gitignored").
- A2, 2026-12-18: `devbox rent up` is the command, and `devbox verify` never rents ("No it never
  rents, devbox rent up by agent or human does").
- A3, 2026-12-18: idle deletion alone by default ("Yes only idle deletion by default").
- A4, 2026-12-18: names and tags carry the project, not the laptop ("server should be tagged, and
  not named after laptop but after project").
- A5, 2026-12-18: one implementation ("We should redo our current implementation so there are no
  2 implemntations").
- A6, 2026-12-18: `devbox hetzner` and `devbox digitalocean` are removed ("remove same names
  nobody using it: devbox hetzner, devbox digitalocean").

## 5. Done means

| ID | Requirement | How to check it | Level |
|---|---|---|---|
| R1 | `devbox rent up hetzner\|digitalocean --count N` makes N ready VMs in one command; `devbox rent up runpod` makes this checkout's pod and refuses `--count` above 1 and `--into` with exit 2 | stub-API tests, and the live run | merged |
| R2 | Each ready VM appears as a target, with its address, pin and password, in the project's `.devbox.env` and in each `--into` file, at mode 0600, and no value reaches the terminal | a test reads the files and the output | merged |
| R3 | A gate from any checkout of the project, or of a project wired with `--into`, spreads its runs over the rented VMs by selection rules 1 to 3 | the live run: two gates at once land on two VMs | proven |
| R4 | `devbox verify` creates no rental on any path: it uses a ready pod of this checkout as rule 4, `--target runpod` with no pod exits 2 naming `devbox rent up runpod`, and a `.devbox.env` that sets `DEVBOX_RENT` is refused with exit 2 and the repair | stub-API tests that count create calls | merged |
| R5 | No code path writes or reuses a per-worktree VM record; `devbox hetzner` and `devbox digitalocean` are gone; `devbox runpod up\|status\|down` runs `devbox rent`; two `up` runs at once pick distinct names under the lock; a legacy record is listed and deleted by `down --all` | tests, and a search for the old record path and commands | merged |
| R6 | The state lives in `.devbox/rented/` of the main checkout, survives the removal of the worktree that rented, is ignored by git, and is never synced | tests, one of them on the sync's file list | merged |
| R7 | A VM's name and tags carry the project and the owner hash, and no laptop name; the owner test reads the tags | stub-API tests of both adapters | merged |
| R8 | A VM deletes itself when idle by default, and at `--hours` while busy when given | a test of the watcher with a past `max-until`, and the provider's API after the live run | merged |
| R9 | `down`, and a gate that finds a VM gone, remove that VM's lines from every file that names it, and the record | stub-API tests | merged |
| R10 | `DEVBOX_TARGET_<NAME>_PASSWORD` opens its target alone, and never appears in an argv | a test with a stub ssh that records its argv and environment | merged |
| R11 | No file of `devbox-digitalocean/` reaches a workspace | a test of both sync filter lists | merged |
| R12 | The rented-targets document, the targets document, the reference, the client README and the layout table describe the commands, the key, rule 4 and the exit codes | read the five files | merged |
