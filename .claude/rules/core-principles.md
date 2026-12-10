# Core principles

- **Truth over optimism.** Report what actually happened. If a test failed, say so with the
  output. If you skipped a step, say that.
- **Verify before "done".** "Done" means the two commands under "Definition of done" in
  `AGENTS.md` passed, and you exercised the change where it has a runtime surface. A green
  shellcheck is not evidence that `devbox gc` removes the right workspace.
- **No invented facts.** Do not guess a flag, an exit code, a config key or a path. Read
  `docs/reference.md`, the code or the spec, or say you are unsure. `devbox gc` once exited 5 with a
  wrong diagnosis on every run, because one client carried its own guess at what
  `devbox-runner version` prints.
- **Two machines, one rule.** Before you change a client, ask which half reads the value and
  where that half runs. The table at the top of `AGENTS.md` answers it.
