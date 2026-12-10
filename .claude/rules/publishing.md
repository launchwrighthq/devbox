# Publishing

This repository is public, and so is `launchwrighthq/devbox-client`, the client tree that
`tools/export-client.sh` generates from it. Every file, comment, fixture, commit message and
tag is published. Nothing may name a machine, a LAN address, a person, an account other than
the publisher's, a project that uses devbox, or a measurement only one of those could produce.

- **Every release runs the global `publish-audit` skill** on the exported tree and the client
  repository before the push. The laptop's global pre-push gate refuses a push to a public
  repository that fails the audit. `/release` holds the procedure.
- **A fixture is never made from a real value.** Use a neutral one: machine id
  `0123456789abcdef`, slug `laptop-app-main-a1b2c3`, targets `lan1` and `vps1`, addresses from
  RFC 5737 such as `192.0.2.10`, round sizes such as `33554432` kB. A test author once copied
  the laptop's real machine-id prefix into a fixture, and a container name and a branch name
  came in the same way, because a real value was at hand.
- **A name in `lib/devbox-lib.sh` is removed in the next release, like any file.** A comment
  keeps the protocol. The client a release ships carries that tag's library byte for byte,
  and `tools/export-client.sh` refuses one that does not.
- **Release tags are immutable.** A tag ruleset blocks update and deletion of `refs/tags/v*`,
  with no bypass actor. A bad release gets a new version. Never try to move or delete a tag.
- **Every commit and tag carries the publisher's author**, never a personal account.
