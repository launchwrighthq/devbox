# The sync sends only git's own entries of the git dir

Date: 2026-12-19
Status: approved (by the operator on 2026-12-19, who started the build after the fix was explained)
Subject: both sync routes send a fixed list of git's own entries of the git dir, and hide every other entry, so a folder another tool writes there never reaches a workspace

## 1. The problem

A gate copies the git dir into the workspace, so git commands inside the workspace work. Both
routes of `client/libexec/devbox-sync` send that dir minus a block list, and the list names only
devbox's own folders:

| Route | What it sends of the git dir | What it leaves out |
|---|---|---|
| A linked worktree | the common dir, as `.git-common/` | `devbox/`, the other worktrees' folders, `devbox-runpod/`, `devbox-hetzner/`, `devbox-digitalocean/` |
| A main checkout | `.git/`, with the source tree | the three rental folders only |

Other tools write into the git dir too. The land script of agent-harness keeps its gate logs in
`land-gates/`, and a project reported a `worktree-archive/` folder of another tool. Each one
travels with every gate, and a folder that a tool rewrites during a sync can end it with rsync
exit 24.

MEASURED on 2026-12-19, a dry run of the main-checkout route on one repository: most of the
entries a gate would send sat under `.git/`. They included the land-gate logs, the private folders
of every other worktree, hook temp files and the hooks. From a main checkout, devbox's own
`devbox/` folder travels too: the records with their logs, the maps and the probe worktree.

A block list fails again with the next tool, so this spec replaces it with an allow list.

## 2. The design

### 2.1 The allow list

Git reads a fixed set of entries in its dir. The sync sends these and nothing else:

| Entry | Why git in the workspace needs it |
|---|---|
| `HEAD` | the current branch |
| `config`, `config.worktree` | the repository settings |
| `objects/` | every commit and file |
| `refs/`, `packed-refs` | the branch and tag names |
| `reftable/` | every ref of a repository in the reftable format, where `refs/` is a placeholder |
| `info/` | the repository's own ignore rules |
| `shallow` | the cut point of a shallow clone |
| `modules/` | the repositories of the submodules |
| `index`, `sharedindex.*` (main checkout only) | the staged state, so `git status` reads the tree clean; a split index keeps most of it in a `sharedindex` file |
| `worktrees/<this worktree>/` (linked worktree only) | its own `HEAD`, `index` and `commondir` |

Every other entry stays on the laptop: `land-gates/`, `worktree-archive/`, `devbox/`, the other
worktrees' folders, `hooks/`, `logs/`, `lfs/`, `FETCH_HEAD`, `ORIG_HEAD` and any folder a tool
adds later.

### 2.2 Hide, not exclude

rsync applies the first rule that matches. The include rules come first, then one `H` rule for
every other entry at the top of the git dir, and one for every other worktree folder. `H` hides an
entry from the sender only, so `--delete` still removes it from the workspace. The first gate
after the upgrade therefore removes what older clients sent, as the rule for `devbox/` already
does today.

On a main checkout, a project's exclude line such as `logs/` is a protect rule on the receiver,
and `H` does not reach the receiver. An `R` rule for every other entry of `.git/` therefore
follows the `H` rule, and both come ahead of the project's rules. Both routes build the allow
list from one function, so the two cannot drift.

### 2.3 The rental folders stay out

An older client kept rental records, with a gate password, in a worktree's own git dir
(`worktrees/<name>/devbox-runpod/` and the like), and for a submodule checkout in
`.git/modules/<sub>/`. The allow list includes both folders whole, so the rules for the three
rental folders stay ahead of the include rules, on both routes. They are `H` rules: an exclude
rule also protects the workspace's copy from `--delete`, and a record that an older client sent
would then stay in the workspace.

### 2.4 What does not change

- The ledger key hashes the sync's dry-run list, which already leaves out `/.git`. Every key stays
  the same.
- The setup key of a workspace lives in `/home/dev/.devbox/setup`, outside the synced tree.
- The server half, the gate verbs and `lib/devbox-lib.sh` stay as they are. No protocol change.
  `VERSION` moves by a patch, to 4.14.1, and no consumer must bump.
- The half: the laptop only.

A project whose tests read an entry outside the list, such as a hook or a reflog, loses that entry
in the workspace. No consumer test known on 2026-12-19 reads one.

## 3. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| R1 | A sync from a linked worktree sends the allow-list entries and this worktree's own folder, and no other entry of the common dir | `tests/test-sync.sh` puts `land-gates/`, an unknown folder, a hook, `devbox/` and a second worktree in the common dir, and finds only the allowed entries in the workspace | merged |
| R2 | A sync from a main checkout sends the allow-list entries of `.git/` with its index, and no other entry of `.git/` | `tests/test-sync.sh` syncs a main checkout with `land-gates/`, `devbox/`, an unknown folder and a linked worktree, and finds only the allowed entries | merged |
| R3 | A workspace copy that holds an entry outside the list loses it at the next sync, on both routes | a test seeds `land-gates/` in each workspace, syncs, and finds it gone | merged |
| R4 | git works in the synced copy on both routes: `git log` reads the commit and `git status` shows no change to a tracked file | a test runs both commands in each synced copy | merged |
| R5 | No rental record of an older client reaches a workspace, from either route | the existing assertions of `tests/test-sync.sh` stay green | merged |
| R6 | The sync's file list, which the ledger key hashes, still names no file under `.git` | a test reads the list of a main checkout and finds no `.git/` line | merged |
| R7 | The manuals name the rule: the `devbox-sync` row of `AGENTS.md` and the sync passage of `docs/architecture.md` or `docs/reference.md` | read both | merged |
| R8 | The gate passes | both commands of "Definition of done" in `AGENTS.md` exit 0 | merged |
