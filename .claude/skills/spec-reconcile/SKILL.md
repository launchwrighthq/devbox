---
name: spec-reconcile
description: Use when the specs in docs/specs/ carry a Status nobody re-read, when asked to find stale or abandoned devbox specs, to check which designs already shipped, or to repair a settled status that names no evidence. Decides per spec whether it is settled, and writes the evidence sentence.
---

# Reconcile the specs against the tree

A `Status:` line is a claim, and nothing in this repository re-reads a claim. This skill
re-reads each one against the code and rewrites the line the code supports.

## 1. Take the census

```bash
for f in "$(git rev-parse --show-toplevel)"/docs/specs/*.md; do
  printf '%s  ' "${f##*/}"
  grep -m1 '^Status:' "$f"
done
```

Judge tracked specs only. `git ls-files docs/specs` lists them. An untracked draft is
nobody's contract, and it may be a peer's work in progress.

## 2. Verify each spec against the tree

Read what the spec asked for, then check each part in the code. A spec that ends in a build
order or phases takes each step as one part.

- **A deliverable often ships under another name.** Search for the concept, not only the
  identifier the spec names, and record the rename in the status sentence.
- **A path that reads as missing may only have moved.** A later spec often moves a file an
  earlier one named.
- **A spec can be settled in the negative.** A decision not to build something is done when
  the tree, or a later spec, records that decision.
- **A status note can be narrower than the code.** The code is what a reader should trust,
  and the note says where they differ.

Use `git grep`, never a recursive `grep -r` over the checkout. A recursive grep reads every
worktree under `.claude/worktrees/`, including a peer's.

## 3. Write the verdict

One block per spec:

```
FILE: <basename>
VERDICT: implemented | in-progress | superseded-by <path> | abandoned | STAY
EVIDENCE: <one sentence naming what it saw, or what is missing>
```

**A spec with one unbuilt part is not settled.** It stays `in-progress`, and its line names
the part that is missing, such as "phases A and C built, B open".

## 4. Apply

Show the operator the verdict table first. Apply only the rows the operator approves.

- Edit the `Status:` line with the Edit tool. A status that wraps onto a second line is
  replaced whole, so no orphaned half survives.
- Keep the old account in a `Status note:` paragraph when it still tells the reader something
  the new line does not.
- A spec stays in `docs/specs/`. This repository has no `archive/` directory, so a settled
  spec never moves and no citation needs a repoint.
- Commit only when the operator asks, as `docs(specs): re-state <n> statuses against main`.
