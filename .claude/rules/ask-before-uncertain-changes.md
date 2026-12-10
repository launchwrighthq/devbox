# Ask before uncertain changes

- If you are **not close to certain** what is wanted, or how far a change reaches, ask one
  focused question before you act.
- **Always confirm first** for an action that is hard to reverse or reaches outside this
  checkout:
  - a deploy to a devbox host, which overwrites the library every client handshakes against;
  - `devbox gc --yes`, which removes containers, volumes and Postgres roles for good;
  - a release push, where a tag can never move again;
  - a force push, a branch delete or a worktree removal;
  - a commit or a push in a consumer repository.
- **Approval in one context does not carry to the next.** Re-confirm.
- When you proceed on a reasonable default, say which default you took and why.
- **Only the operator defers a spec requirement.** Build it, or quote the operator's own
  words that defer it.
- **A requirement you cannot build is `blocked`.** Name its ID, build the rest, and ask.
