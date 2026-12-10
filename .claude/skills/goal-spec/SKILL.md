---
name: goal-spec
description: Use when the operator types /goal-spec, or asks to implement a devbox spec until it is fully done, not to stop until the spec is implemented, or to keep working until the spec is done.
---

# goal-spec

A goal that ends only when the saved spec audit shows zero open rows. The Stop hook
`.claude/hooks/goal-spec.py` reads the audit and git, never the chat. `/spec-audit` writes that
audit.

## Start

```bash
python3 -B "$(git rev-parse --show-toplevel)/.claude/hooks/goal-spec.py" start <args>
# <args>: [--base <branch>] [--level merged|pushed] [spec path or stem ...]
# no spec takes the session's unsettled one
```

- Exit 3 prints the candidates, numbered. Ask the operator ONE question that lists them. Then
  run `start` again with the chosen paths.
- Exit 1 names what is missing. Pass a spec path.
- Your first reply line is one plain sentence naming the spec and the level.

## The level

`merged` IS the operator's ask to land on local `main` with `/land`. `pushed` IS the ask to
also run `git push origin main`. Do nothing beyond the level: no push at `merged`, no release
and no deploy at either.

A spec whose rows reach `released` or `deployed` needs the operator's separate word for
`/release` or `/deploy`. Start the goal at `pushed`, and audit those rows at their own
level once the operator approves that step.

## Build it the house way

1. A worktree under `.claude/worktrees/<name>`, from local `main`.
   `.claude/rules/peer-sessions.md` says why.
2. Each agent brief lists the requirement IDs it covers AND the IDs it leaves out.
3. Agents sharing a worktree own disjoint files. The integration owner commits by named path.
4. Nothing is done before both commands under "Definition of done" in `AGENTS.md` pass.
5. Never `git stash`.
6. Consider every wiring row that `.claude/skills/spec-write/SKILL.md` section 4 lists: both
   READMEs, the export list, `server/install.sh`, the `AGENTS.md` layout table, and the
   protocol bump with its redeploy.

## A requirement you cannot build

Mark it `blocked` with the question for the operator, and keep building the rest. End the turn
with a question that names each blocked ID. Never defer a requirement yourself. Only the
operator defers.

## Before the turn that finishes the goal

Run `/spec-audit <spec>`. The Stop hook reads only the saved audit, so a goal with no fresh
audit holds the turn.

Never run the built-in `/goal` at the same time. Its checker reads the chat and forbids a
question to the operator.

## Status and clear

```bash
python3 -B "$(git rev-parse --show-toplevel)/.claude/hooks/goal-spec.py" status   # the goal and its last verdict
python3 -B "$(git rev-parse --show-toplevel)/.claude/hooks/goal-spec.py" clear    # end the goal
```

`/goal-spec status` and `/goal-spec clear` run these.
