# devbox, for Claude Code

@AGENTS.md

## Claude Code specifics

- **`.claude/rules/*.md` load by themselves.** Claude Code discovers the directory, so
  **never add an `@` line for one**, or it loads twice. `.claude/rules/README.md` lists them.
- **The memory index is injected once per session** by the SessionStart hook in
  `.claude/settings.json`. `.claude/hooks/load-memory.sh` and `.claude/hooks/inject-memory.py`
  do the work, so `.claude/memory/memory.md` needs no import either.
- **Other sessions may share this checkout.** Read `.claude/rules/peer-sessions.md` before you
  remove a worktree, delete a branch or push.
- **Every file in this repository is published.** `.claude/rules/publishing.md` says how a
  commit and a release stay clean.
- **`/goal-spec` activates the saved-audit Stop hook** in `.claude/hooks/goal-spec.py`. The
  built-in `/goal` checks chat only.
- Use the matching skill:

| Skill | Use it to |
|---|---|
| `/spec-write` | write or revise a spec in `docs/specs/` |
| `/spec-audit` | check a spec against `main` with a fresh auditor agent |
| `/spec-reconcile` | re-state specs whose `Status:` nobody re-read |
| `/goal-spec` | build a spec until its audit has no open row |
| `/work-status` | list what this session and its agents finished and left open |
| `/land` | merge a finished branch onto local `main` |
| `/branch-audit` | judge what each worktree and branch holds before you remove one |
| `/release` | tag a release, export the client, run the global `publish-audit` skill, then push |
| `/deploy` | deploy one target from a deployment directory, then prove it with `devbox doctor` from a consumer |
