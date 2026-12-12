# devbox, for Claude Code

@AGENTS.md

## Claude Code specifics

- **`.claude/rules/*.md` load by themselves.** Claude Code discovers the directory, so
  **never add an `@` line for one**, or it loads twice. `.claude/rules/README.md` lists them.
- **agent-harness installs the hooks, the `lw-*` skills and the rules in `.claude/rules/lw/`.**
  `.agents/harness.toml` holds the project facts, and `.agents/devbox/harness.toml` the devbox
  git hooks. Change a fact there, never an installed file, then run
  `python3 .claude/agent-harness/bin/ah install --project`.
- **The memory index is injected once per session** by the harness `load-memory` hook, so
  `.claude/memory/memory.md` needs no import either.
- **Other sessions may share this checkout.** Read `.claude/rules/peer-sessions.md` before you
  remove a worktree, delete a branch or push.
- **Every file in this repository is published.** `.claude/rules/publishing.md` says how a
  commit and a release stay clean.
- **`/lw-goal-spec` activates the saved-audit Stop hook** of the harness. The built-in `/goal`
  checks chat only.
- Use the matching skill:

| Skill | Use it to |
|---|---|
| `/lw-spec-write` | write or revise a spec in `docs/specs/` |
| `/lw-spec-audit` | check a spec against `main` with a fresh auditor agent |
| `/lw-spec-reconcile` | re-state specs whose `Status:` nobody re-read |
| `/lw-goal-spec` | build a spec until its audit has no open row |
| `/lw-work-status` | list what this session and its agents finished and left open |
| `/lw-land` | merge a finished branch onto local `main` |
| `/lw-branch-audit` | judge what each worktree and branch holds before you remove one |
| `/release` | tag a release, export the client, run the global `publish-audit` skill, then push |
| `/deploy` | deploy one target from a deployment directory, then prove it with `devbox doctor` from a consumer |
