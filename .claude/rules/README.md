# Rules

Every file here loads in every session. Treat each one as a MUST unless the user explicitly
overrides it. `AGENTS.md` is the single source of the project rules, so a rule here adds a
Claude Code habit or a fact `AGENTS.md` does not hold, and points to `AGENTS.md` for the rest.

| Rule | What it prevents |
|---|---|
| `core-principles.md` | a "done" nobody verified, and a guessed name |
| `simplicity-first.md` | a second copy of a rule both halves apply |
| `error-handling-standards.md` | a silent skip that reads as green |
| `git-workflow-standards.md` | an unasked commit, a mixed commit, a push to the wrong remote |
| `security-standards.md` | a secret in an argv, a log or a file Claude read |
| `spec-format.md` | a spec outside `docs/specs/`, or one with no checkable requirements |
| `comments.md` | an incident comment that names a project, a machine or a person |
| `no-ai-slop.md` | code and prose that look reasonable and say nothing |
| `self-review-protocol.md` | a diff declared done before the gate ran |
| `operator-report.md` | a report the operator has to decode |
| `ask-before-uncertain-changes.md` | a hard-to-reverse action taken on a guess |
| `publishing.md` | a private name or a real value published in this repository or its client |
| `peer-sessions.md` | one session destroying another session's live work |

Keep each rule short. Each one states the failure it prevents.
