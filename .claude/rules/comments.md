# Comments

`AGENTS.md` "Comments record incidents" is the rule. Every comment states a measured failure,
and you never delete one to tidy up. This file adds three facts that rule does not hold.

- **Every comment is published.** This repository is public, and `tools/export-client.sh`
  copies the client half into `launchwrighthq/devbox-client` as well. State the incident
  generically: the failure and its measure, never the project, the machine, the person or a
  count that identifies one. A project name becomes "a project". A host's figures become a
  ratio or a neutral example. A commit hash becomes the incident it named, because a hash
  points at nothing in another history. `publishing.md` holds the rest.
- **A comment edit in `lib/devbox-lib.sh` keeps the protocol.** The handshake compares the
  protocol integer only, and the library's sha256 is a report. One protocol version once
  existed only because two private names left a comment there, when every byte refused.
- **A `# shellcheck disable=SCxxxx` is a directive, not prose.** It sits on the line above
  the finding, names one code and carries a reason, as `AGENTS.md` says.

A `TODO` carries a name and a date, or it goes into the spec that owns the open question.
