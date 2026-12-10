---
name: land
description: Land a finished devbox branch on local main when the user asks to land or merge locally. Merges main into the branch in its worktree, runs the AGENTS.md gate there, then fast-forwards the shared checkout so its ref, index and files move together. Never pushes.
---

# Land on local main

A landing request authorises committing the task's named files and merging them onto local
`main`. It does not authorise a push, a release or a deploy. This repository has no land
script, so these steps are the procedure. `<main>` is the shared checkout that holds `main`,
the first `worktree` line of `git worktree list --porcelain`. `<wt>` is the branch's worktree,
an absolute path under `<main>/.claude/worktrees/`.

0. **Work from the worktree.** The session's working directory is `<wt>`: run `cd <wt>` once.
   `.claude/hooks/workspace-guard.py` refuses a git write into any checkout that is not the
   session's own, with the one exception of the fast-forward in step 5.
1. **Commit in the worktree, by name.** `git -C <wt> status --short`, then
   `git -C <wt> add <each file>` and commit. Never `git add -A`.
2. **Merge local `main` in.** `git -C <wt> merge main`. Resolve any conflict in the worktree.
3. **Run the gate in the worktree.** Both commands under "Definition of done" in `AGENTS.md`,
   as they stand, from the worktree root: `cd <wt> && bash tests/run-tests.sh`, then the
   shellcheck line the same way. `AGENTS.md` requires the repository root as the working
   directory, so these two are the one place a `cd` precedes a relative path. Both must pass.
4. **Check the shared checkout.** `git -C <main> symbolic-ref --short HEAD` must print
   `main`. Anything else means a session switched it: stop and report.
5. **Fast-forward it.** `git -C <main> merge --ff-only <branch>`. A merge in the checkout
   that holds `main` moves the ref, the index and the files together.
   - It refuses when `main` moved since step 2. Go back to step 2.
   - It refuses when a peer's uncommitted file sits on a path your branch changes. Report the
     path and wait for that session. Never stash, restore, delete or commit that file.
6. **Prove it.** `git -C <main> rev-parse main` equals `git -C <wt> rev-parse HEAD`, and
   `git -C <main> status --short` shows no path your branch touched.

Never move `main` with `git update-ref`, `git branch -f` or a push into the checkout. Each
writes the ref alone, and the shared checkout then shows the landing inverted.

A landing is `merged`. A push to `origin` takes the user's separate instruction, and then it
is `git -C <main> push origin main`, a named ref. Leave the worktree and the branch in
place. The next `/branch-audit` offers them.

Skip the gate only when the user asks for that exception, and report that it did not run.
