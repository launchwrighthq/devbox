---
name: spec-write
description: Use when you write a spec, write a design document, write a plan, revise a spec, or need a design before a new subcommand, server verb or deploy step in devbox. Covers the file name and location in docs/specs/, the header block, numbered sections, and the closing Done means table that /spec-audit reads.
---

# Write a spec

A spec is one markdown file in `docs/specs/`. No renderer exists in this repository, so the
markdown is the page a reviewer reads. `.claude/rules/spec-format.md` is the short form of
this skill.

## 1. Where the file goes

`docs/specs/YYYY-MM-DD-<slug>-design.md`, dated the day you write it. A plan, an analysis and
a proposal go in the same directory. In a worktree, write it under
`.claude/worktrees/<name>/docs/specs/`, and give the operator that absolute path.

Read the newest spec in `docs/specs/` and the documents in `docs/` first. A new design usually
continues an older one, and its opening paragraph says which.

## 2. The header block

```
# <Title>

Date: 2026-11-12
Status: draft
Subject: <one line that says what the spec decides>
```

`Status:` opens with one word:

| Word | Means |
|---|---|
| `draft` | nobody approved it yet |
| `design` | approved, nothing built |
| `in-progress` | part built; the line names the part that is missing |
| `implemented` | built; the line names the evidence |
| `superseded-by <path>` | another spec replaced it; the path resolves |
| `abandoned` | built and reverted, or rejected; kept as the record of why |

**A settled status names its evidence on the same line**, or in a `Status note:` paragraph
under the header. The note also records where the code went wider or narrower than the
text, because the code is then what a reader should trust.

## 3. How to write the content

- Number the sections `## 1.`, `### 1.1`, with no trailing dot after the second number.
- Put a measurement in, with its date, in place of the bare claim it backs: a wall clock, a
  token count or a load average. The spec is public, so the measurement names no host.
- Say which half each change touches: the laptop, the host, or both through
  `lib/devbox-lib.sh`. A change that makes the two halves disagree bumps
  `DEVBOX_PROTOCOL_VERSION` and the release major (`AGENTS.md` says which), and the spec says
  so.
- Name the exit code of every new refusal, against `docs/reference.md` "Exit codes".
- State the version effect: does `VERSION` move, does the protocol move, and must every
  consumer bump.
- Copy `skeleton.md` from this directory and extend it. It shows the shape only. Its feature
  and its claims about the pool are invented, so never cite it as a fact about the code.

## 4. Done means

The last numbered section is `## N. Done means`. It is one table:

```
| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| D1 | gc refuses a keep-list that names no workspace on the host | a test runs gc with an unknown root and finds exit 2 and nothing removed | merged |
```

- **One row per requirement.** Reuse the spec's decision IDs (`D1`) where they exist. Number
  any other row `R1`, `R2`.
- **A row states what must be TRUE, never where the code sits.** "`devbox gc` refuses
  `--reset`" is a behaviour. "`--reset` is gone from the parser" is a shape, and a reviewer
  holding a shape has to hold it exactly.
- **Level is one rung** from `.claude/rules/operator-report.md`: `built`, `merged`, `pushed`,
  `released`, `deployed` or `proven`.
- **Consider every wiring row, and add each one that applies:**
  - `docs/reference.md`, `docs/operating.md`, and `packaging/client/README.md`, the page of the client distribution;
  - a new test, and whether `tools/export-client.sh` must export it;
  - `server/install.sh`, when the host gains a file, a timer or a config key;
  - `server/systemd/`, and the schedule table in `AGENTS.md`;
  - the `AGENTS.md` layout table, when a file is added or moved;
  - `DEVBOX_PROTOCOL_VERSION` and the `docs/reference.md` sentence that names it;
  - the redeploy, and a pin bump in every consumer, when the protocol moves.
- **A change the operator asks for after approval becomes a row first.** Number it `A1`,
  `A2`, and write the date the operator asked. Then continue the work.
- **When the operator approves a spec, ask whether to commit it.** Until then it stays
  untracked.

`/spec-audit` reads this table and checks each row against `main`. `/goal-spec` holds the work
until that audit has no open row. A requirement that lives only in the chat reaches neither.
