# Git workflow

- **Commit and push only when asked.** On `main`, create a branch in a worktree first.
  `peer-sessions.md` says where the worktree goes.
- **Conventional commits**: `type(scope): summary`, imperative mood. The scope is the part
  you changed: `client`, `server`, `lib`, `tools`, `doctor`, `packaging`, `release`.
- **The body says why, and carries the evidence.** The comments in this repository are its
  design record, and the commit body is the second half of it.
- **Small, focused commits.** Never mix a refactor with a fix.
- **Name the files you commit.** Never `git add -A` or `git add .`. A peer's uncommitted
  file in the shared checkout then lands in your commit.
- **Never `git stash`.** Every worktree shares one stash stack, so a pop can take a peer's work.
- **The remote is `origin`.** `git push origin main` pushes `main`, and only when asked.
- **Push named refs only.** Never `--all`, `--mirror` or `--tags`. `peer-sessions.md` says why.
- **A change that makes the two halves disagree bumps `DEVBOX_PROTOCOL_VERSION` in the same
  commit**, and the release major with it. `AGENTS.md` says which changes those are.
- **Never commit** anything under `.claude/logs/`, `.claude/state/` or `.claude/worktrees/`.
