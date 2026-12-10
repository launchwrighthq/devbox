---
name: branch-audit
description: Use when asked whether devbox branches are really unmerged, what a worktree is for, to clean up worktrees, branches or stray folders under .claude/worktrees, before deleting any branch or worktree, or when a branch says "ahead 24" and nobody knows if that is real. Says what each ref holds that main does not, judges whether it is still wanted, proposes a plan, and runs only the rows the operator approves.
---

# Auditing worktrees and branches

**The question is never "how many commits ahead". It is: if this ref vanished now, what
content would be gone, and whose is it?** Other sessions work in this checkout's worktrees, so
read `.claude/rules/peer-sessions.md` first. This skill carries no script. The commands below
are the audit.

Five steps, in this order. Never skip to step 5.

## 1. Report

```bash
R="$(git worktree list --porcelain | sed -n '1s/^worktree //p')"  # the main checkout
git -C "$R" fetch origin
git -C "$R" worktree list --porcelain
git -C "$R" branch -vv
git -C "$R" branch -r
ls -la "$R/.claude/worktrees/"
```

For each worktree `W` on branch `B`, collect:

| Check | Command |
|---|---|
| a process works in it | `ls -l /proc/[0-9]*/cwd 2>/dev/null \| grep -F "$W"` (the stderr is processes that exited or belong to another user) |
| a lock | a `locked` line under `W` in `git worktree list --porcelain` |
| uncommitted work | `git -C "$W" status --porcelain` |
| touched recently | `find "$W" -path "$W/.git" -prune -o -type f -mmin -1440 -print -quit` |
| merged | `git -C "$R" merge-base --is-ancestor "$B" main` |
| absorbed | `git -C "$R" cherry main "$B"`: a `-` line is in main by patch id |
| new content | for each file in `git -C "$R" diff --name-only main..."$B"`, compare `git -C "$R" rev-parse "$B:<file>"` with `main:<file>` |
| size | `du -sh "$W"` |

A folder under `.claude/worktrees/` that git does not list is a stray folder. Report its size,
owner and newest file.

### The verdicts

A worktree takes the first that applies.

| Verdict | Means | Offered |
|---|---|---|
| IN USE | a process works in it, or a lock names a live owner | never |
| IN PROGRESS | a file in it changed in the last 24 hours | never |
| UNCOMMITTED | a tracked change, or an untracked file found nowhere else | after step 2 |
| UNMERGED | a commit carries content main lacks | after step 2 |
| ABSORBED | every changed file matches main under other commits | yes |
| MERGED | every commit is in main | yes |

## 2. Judge

For every UNCOMMITTED and UNMERGED row and every stray folder, read what it holds and decide
VALUABLE or GARBAGE. One line of evidence, and the evidence is a comparison:

- main carries a newer version: `git -C "$R" diff main -- <path>`;
- the work landed under another commit: `git -C "$R" log main --oneline -S '<distinctive line>'`;
- nothing else holds it, which makes it VALUABLE.

For an UNMERGED branch, read `git -C "$R" log --oneline main.."$B"` and check `docs/specs/`
for whether what it builds is still the plan.

## 3. Propose

One table: the row id (`remove:<name>`, `branch:<name>`, `remote:<name>`, `stray:<name>`), the
verdict, the action, the evidence. Mark each row this session created. Every other row may be
a peer's.

- A VALUABLE row's action is to save it first: commit it on its branch and `/land` it.
- A remote branch and a stray folder are printed commands, never run by this skill.

## 4. Wait

Stop. The operator approves rows by id. A row this session did not create runs only when the
operator names its id in this turn. Approval of one plan does not carry to the next run.

## 5. Execute

Check each approved row again just before it runs. A worktree that turned IN USE or IN
PROGRESS since step 1 is refused: audit again and ask again.

- A worktree: `git -C "$R" worktree remove <path>`. **Never `--force`.** A forced removal
  once deleted a peer session's live work. If git refuses, report why.
- A branch: `git -C "$R" branch -d <name>`. Use `-D` only for an ABSORBED row whose content
  check you showed, and only with the operator's word for that row.
- A remote branch: hand over `git -C "$R" push origin --delete <name>`, and run it only when
  the operator approved that exact command in this turn.
- A stray folder: hand over `rm -rf <literal absolute path>` on the same terms.

Report what was removed, the megabytes freed, and `df -h "$R"`.
