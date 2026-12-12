# Peer sessions

Other Claude sessions share this checkout and its worktrees. Their work is live and often
uncommitted, and you cannot see it in your own context.

- **Work in your own worktree** under `.claude/worktrees/<name>`, and stay in it. Leave the
  shared checkout on `main`.
- **Never remove a worktree or delete a branch you did not create in this session.** A forced
  worktree removal once deleted another session's live work. Without
  `--force`, `git worktree remove` refuses a worktree with uncommitted changes, and `--force`
  skipped that check.
- **Before you remove even your own worktree**, run `/lw-branch-audit`. A peer may have started
  work in it after you.
- **Push named refs only.** `git push origin <branch>`, or `main` when the operator asks. Never
  `--all`, `--mirror` or `--tags`. Each of those publishes a peer's half-built branch, and
  `--mirror` deletes remote refs this checkout does not hold.
- **Never `git stash`, never `git add -A`, never `git restore <directory>`.** Each one takes
  or destroys a peer's uncommitted file.
- **Land with `/lw-land`.** It moves `main` with its index and files together. A bare ref move
  (`git update-ref`, `git branch -f main`) leaves the shared checkout showing the landing
  inverted, and a peer's next commit reverts it.
- **A peer's file blocks you? Wait, or ask.** Never edit, restore or delete it to get past.
