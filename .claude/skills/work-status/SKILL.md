---
name: work-status
description: Use when the user asks what this devbox session is doing, what is in progress or unfinished, who is working on what, whether something they typed in the chat or a section of the spec was dropped, or when they type /work-status.
---

# work-status

`work_status.py` reads `docs/specs/`. `/spec-audit` also imports it to read the session
transcript. Run it first.

```bash
python3 -B "$(git rev-parse --show-toplevel)/.claude/skills/work-status/work_status.py"
# --since 12h     move the anchor; default is the newest spec
# --all           finished rows of any age, no cap
# --spec <path>   read this spec, not the newest named
# --session <id>  a peer session by id
```

A `reported` row whose agent you still see running is `running`: a finish notification can
arrive before the agent stops writing.

## What to print

1. One table, columns `Task | Solution | Who | Status | Last seen`, finished first and open
   last: `merged`, `landed`, `reported`, `stopped`, `failed`, then `running`, then the items
   the user owes. Within a state, oldest first.
2. One row per agent or background job, never one per spec section. `Who` is the agent's
   description and short id, `me` for the main agent, `peer <name>`, or `you` when the user
   owes an action.
3. One line per `unanswered` chat item that is not in the table, quoted.
4. One line per spec the session named that is unsettled or has an open audit: basename,
   Status, audit state. Offer `/spec-audit` for a spec that reads not audited.

Times are local, as the digest header says.

## States

`running` spawned, with no finish notification. `reported` finished, nothing landed in its
window. `landed` its worktree gained a commit during its run. `merged` that worktree's tip is
on `main`. `stopped` the agent was stopped. `failed` a non-completed notification or a
non-zero exit. `unanswered` a chat row no assistant text followed.

## Mistakes

| Mistake | Instead |
|---|---|
| Reading only the transcript's tail | An open ask of any age is in the digest |
| Rebuilding "unfinished" from status prose | Rows come from records; prose feeds `Solution` |
| Reporting from memory after a compaction | Run the script; the file has what the context lost |
| Hiding an unfinished item because it is old | Unfinished never hides; `--all` and `--since` move the line |
