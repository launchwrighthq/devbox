# No AI slop

Generated code passes review because each line looks reasonable, then nobody can find the
logic. This rule names the shapes, so a reviewer can reject one by name in source, comments,
commit messages and PR text.

## In code

- **No adjective names.** `enhanced_`, `improved_`, `smart_`, `_v2`, `_new`, `_final`,
  `helper_`, `utils.sh`, `common.sh`. Name what it does: `devbox_pg_ident`, `pool_may_grant`.
- **No defensive wrapping that hides.** An `|| true` added "to be safe" turns a bug into a
  silent wrong answer. See `error-handling-standards.md`.
- **No speculative abstraction.** A config key nothing sets. A flag no caller passes. A
  function with one caller and no second in sight.
- **No emoji** in code, output, comments or commit messages.
- **No commented-out code, and no `# TODO: implement`.**
- **No reformatting or renaming outside the change you were asked for.** `deploy.sh` is
  81 KB, and a diff that reflows it cannot be reviewed.

## In prose

- **No banner comments** such as `# ===== HELPERS =====` over three functions. The existing
  `# ── the payload ──` section rules mark a real phase of a long script, so keep those.
- **No hedging.** "This should work", "in theory". You ran it or you did not.
- **No em dashes.** A period, a colon, a comma or parentheses always works.
- **No closing flourish.** The last line is the last concrete point. No "In conclusion", no
  summary paragraph that restates the answer, no closing metaphor.
- **No filler words.** delve, leverage, utilize, facilitate, robust, streamline, seamless,
  cutting-edge, game changer, transformative, paramount, "it's worth noting", "at its core".
  A term of art keeps its meaning: a test harness is still a test harness.
- **No binary contrast.** "It's not X, it's Y." State Y.
- **No puffery and no weasel attribution.** "Plays a vital role", "experts agree". State the
  fact, or name the source.
- **One word per concept.** A handler stays a handler, not a resolver, then a hook.

## The test for your own diff

Read it as if someone else wrote it. For each line, ask whether removing it loses
information. A line that survives only because it "adds context" is slop. Delete it.
