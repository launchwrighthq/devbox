# Spec format

A spec is a markdown file in `docs/specs/`. Never an Artifact, never a wall of chat. This holds
for anything the user calls a spec, including a design, a plan, an analysis or a proposal.

- **Name it `YYYY-MM-DD-<slug>-design.md`**, dated the day you write it.
- **The header is an H1, then `Date:`, `Status:` and an optional `Subject:` line.**
  `.claude/skills/lw-spec-write/skeleton.md` shows the shape.
- **`Status:` opens with one word**: `draft`, `design`, `in-progress`, `implemented`,
  `superseded-by <path>` or `abandoned`. A settled status names its evidence on the same line,
  and a longer account goes in a `Status note:` paragraph below the header.
- **Number the sections** `## 1.`, `### 1.1`. A reader then cites "section 7.2".
- **The last section of a new spec is `## N. Done means`**, one table of checkable
  requirements. `/lw-spec-audit` reads it. A spec that ends in a build order or phases instead
  gets an audit that derives its rows from that section.
- **No renderer exists here.** The markdown is the page. Commit it when the operator approves
  the spec, and only then.

`.claude/skills/lw-spec-write/SKILL.md` holds the full procedure and a skeleton.
