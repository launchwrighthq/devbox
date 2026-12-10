# Security

- **A secret never travels in an argv**, on either machine. `AGENTS.md` holds the rule and
  the `install.sh` incident behind it. Read it before you add an `ssh host '...'` that
  carries a value.
- **Never read a real `.env*` or `.devbox.env` with a shell tool.** A consumer's
  `.devbox.env` names hosts and can carry gate credentials. Read the matching `.example`
  for key names.
- **Never print `/etc/devbox/pgpassword`** or any file under `/etc/devbox/` that holds a
  credential. Prove it exists with `test -s`, never with `cat`.
- **Only `devbox-ssh-install` writes `~/.ssh/config`**, and only on request. `AGENTS.md`
  says why. Doctor and deploy print the block.
- **Quote every expansion that reaches a remote shell.** A command built as a string for
  `ssh` is expanded twice. Prefer a quoted heredoc on stdin.
- **Log the host, never the credential.** A message may name the ssh destination and the
  file path. It never prints the value.
- **Everything here is published.** `publishing.md` covers what may not appear.
