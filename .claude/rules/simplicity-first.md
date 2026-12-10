# Simplicity first

- **The simplest solution that fully solves the problem.** Complexity earns its place or it
  does not go in.
- **Reuse, then extend, then add.** Look in `lib/devbox-lib.sh` and `tests/lib.sh` before
  you write a function. A rule that both halves apply lives in the library once, and
  `AGENTS.md` says why.
- **Two copies is the trigger to refactor.** Three clients once carried three parses of the
  version answer, and one of them went stale.
- **No new prerequisite.** The tests parse with `grep`, `sed` and `awk`, because a test that
  needs `jq` or a TOML reader silently stops running on a machine without one. Only
  `tools/export-client.sh` requires `jq`, and it says so before it starts.
- **Delete dead code you make obsolete.**
- **No abstraction for a need that does not exist yet.** `no-ai-slop.md` names the shapes.
