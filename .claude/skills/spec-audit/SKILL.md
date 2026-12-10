---
name: spec-audit
description: Use when checking whether a devbox spec is implemented, auditing a spec against main, asking what from a spec is not done, before saying a spec is done, when the goal-spec Stop hook asks for an audit, for a sweep of the open specs in docs/specs/, or when the user types /spec-audit.
---

# spec-audit

The script lists. A fresh agent judges. The builder never audits its own work.

`spec_audit.py`, `audit_file.py` and `../work-status/work_status.py` read `docs/specs/`.
`<main>` below is the main checkout, the first `worktree` line of
`git worktree list --porcelain`. The audit is saved in `<main>/.claude/state/spec-audit/`,
where the `goal-spec` Stop hook reads it, from every worktree.

## 1. Digest

```bash
python3 -B "$(git rev-parse --show-toplevel)/.claude/skills/spec-audit/spec_audit.py" digest <spec>...
# --session [id]  add every spec this session named, and the operator's later messages
# --open          add every unsettled spec in docs/specs/, tracked or not
# --json          the same, as JSON
# --base <branch> the branch to audit against; default main
```

A spec is a path, a basename or a stem. The digest prints the base branch and its commit. Per
spec it prints the Status, whether git tracks the file, the requirement rows, the amendment
candidates and the related branches. A spec with a `Done means` table gives its rows. An older
spec gives one row per numbered heading, so tell the auditor to judge the build order or
phases section first and the other headings as context.

The base branch is `main` unless a goal names another. `goal-spec.py status` prints the goal's
base.

## 2. One auditor per spec

Dispatch one Agent per spec, in the foreground, with `subagent_type: "general-purpose"` and
`description: "spec-audit <stem>"`. The Stop hook accepts an audit only from an agent whose
description starts with `spec-audit`, and `record` finds that agent by the stem after the
prefix. Give the agent this prompt, filled in with absolute paths, and nothing from your
context.

```text
You audit one spec against <base>. You did not build it. Trust no report of it.

Spec: <absolute spec path>
Stem: <stem>
Level: <built, merged, pushed, released, deployed or proven; merged when no goal names one>
Digest:
<this spec's section of the digest, pasted whole, and its Base line>

Rules:
1. Read-only on the code. Write one file only:
   <main>/.claude/state/spec-audit-rows/<stem>.json
   No edit, commit, stash, checkout or reset.
2. Verify each requested behaviour on <base> by its concept, not its identifier. Use
   `git -C <main> grep -n <term> <base>` and `git log <base>`. Never a recursive grep: it
   reads every worktree under .claude/worktrees/. Try the names a builder would pick. At
   level `built` only, read this branch in place of <base>: <branch, or "none">.
3. A gap needs the requirement it violates, a reachable trigger, evidence from the code, and
   a real effect. Explicit requirements stay required. Do not invent requirements from
   unsupported inputs or hand-corrupted state. A credible security, data-loss or leak of a
   private name still matters. Polish cannot keep a row open. A deliverable may ship
   under another name; a decision not to build something is done when <base> records it.
4. Work not on <base>: commits on a branch only are `branch-only`; changes in a worktree that
   nobody committed are `uncommitted`.
5. An amendment candidate that changed the scope and has no row becomes a new row: A1, A2.
   The operator's words are its requirement.
6. `deferred-by-operator` needs the operator's words from the digest in `quote`. A deferral
   by an agent, a plan or a brief is `missing`.
7. `blocked` needs `question`: the one question the operator must answer.
8. States: done, partly, missing, branch-only, uncommitted, deferred-by-operator, blocked.
   A row is {"id", "requirement", "state", "evidence"}, plus "quote" or "question".
   Evidence names a file and line, a commit, or the search that found nothing.
9. At level `released` or higher, a row is done only when `git -C <main> ls-remote --tags
   origin` and `git ls-remote --tags https://github.com/launchwrighthq/devbox-client.git`
   both show the release tag.
10. Before recording, compare `git -C <main> rev-parse <base>` with the digest's Base line.
    If <base> moved, verify again each row the new commits touch.
11. Run record yourself, so your own subagent file is the auditor:
    python3 -B <main>/.claude/skills/spec-audit/spec_audit.py record <stem> --rows <main>/.claude/state/spec-audit-rows/<stem>.json --level <level> --base <base>
12. Return the table that record prints, verbatim, and nothing else.
```

## 3. Report

Print three plain lines first. At most 60 words, no paths, no identifiers.

```text
Done: <one plain sentence>
Not done: <one plain sentence, or "nothing">
Needs you: <one plain sentence, or "nothing">
```

Then print the table the auditor returned. `spec_audit.py table <stem>` prints it again. The
table ends with the `Status:` line the audit supports. Print it as a suggestion. This skill
never edits a `Status:` line, and never settles a spec with an open row.

## The `--open` sweep

Run `digest --open`. Audit at most four specs in parallel: four foreground Agent calls in one
message, then the next four. Then print one line per spec with open rows, most open first.

## Mistakes

| Mistake | Instead |
|---|---|
| Auditing from the builder's own context | A fresh agent gets the digest and nothing else |
| Accepting a deferral with no quote | Only the operator's quoted words make `deferred-by-operator` |
| Grepping only the identifier the spec names | Search for the concept; a deliverable ships under another name |
| Recording after the base moved past the audited commit | Compare with the digest's Base line, verify again, then record |
| The main agent writes the rows or runs `record` | The auditor runs `record`, or the Stop hook refuses the audit |
| Skipping a later chat message because the spec text did not change | A message that changed the scope is an `A` row |
