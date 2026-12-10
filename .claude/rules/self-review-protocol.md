# Self-review protocol

Before you declare any code task complete:

1. **Re-read your own diff end to end** with `git diff`. Would you approve it? Is every
   changed line one you meant to change?
2. **Run both commands under "Definition of done" in `AGENTS.md`**, as they stand, from the
   repository root. Green tests, and a shellcheck that prints nothing and exits 0. Never relax
   a check to make a finding go away.
3. **Did you touch `lib/devbox-lib.sh` or a gate verb?** Decide whether the two halves now
   disagree, by the rule in `AGENTS.md`. If they do, `DEVBOX_PROTOCOL_VERSION`, the major in
   `VERSION`, the pinned values in `tests/test-devbox-lib.sh` and the `docs/reference.md` sentence that
   names the protocol moved in the same diff.
4. **Every file you touch is published.** `publishing.md` says what may not appear. Did you
   touch a client file? Then run `tools/export-client.sh` into an empty scratch directory and
   read its verdict.
5. **Apply `no-ai-slop.md` and `comments.md` to every added line.**
6. **Exercise the change where it has a runtime surface.** Run the subcommand, or a
   `--dry-run` against the host. A passing unit test is not evidence that a real gate runs.
7. **State plainly** what you did not do, what you skipped and what you are unsure of.
