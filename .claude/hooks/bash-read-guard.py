#!/usr/bin/env python3
"""Refuse a Bash command that reads a credential file.

The settings file carries no `Read()` deny rule, so this is all that stands between a habit and
`cat .env.local`: every `.env*` and `.devbox.env` that is not an `.example`, the key and
certificate family, and the host's Postgres password over ssh. `deny-env-reads.sh` gates `.env.production` and `*.secret` against ANY
command; this one gates on a reader. A command naming no secret gets no verdict, because an
`allow` from a PreToolUse hook would bypass the permission rules rather than defer to them.
"""

from __future__ import annotations

import json
import posixpath
import re
import shlex
import sys

# Commands whose arguments the harness resolves against the Read deny rules.
# Anything not in here falls through untouched.
READERS = {
    "awk",
    "cat",
    "column",
    "cmp",
    "cut",
    "diff",
    "egrep",
    "fgrep",
    "file",
    "find",
    "grep",
    "head",
    "jq",
    "less",
    "ls",
    "more",
    "nl",
    "od",
    "rg",
    "sed",
    "sort",
    "stat",
    "strings",
    "tail",
    "tree",
    "uniq",
    "wc",
    "xxd",
    "yq",
}

SECRET_BASENAME = re.compile(
    r"""^(
        \.env(\..+)?
      | \.devbox\.env
      | .+\.(pem|key|p12|pfx|secret)
      | id_rsa.*
      | id_ed25519.*
      | \.netrc
      | \.git-credentials
    )$""",
    re.VERBOSE,
)

# The host keeps the Postgres password at `/etc/devbox/pgpassword`, and a workspace reads it at
# `/run/secrets/pgpassword`. Neither exists on the laptop, so the read that leaks it runs over
# ssh or docker. It is matched on the full path, because the code names the bare basename.
HOST_SECRET = re.compile(r"(/etc/devbox|/run/secrets)/pgpassword(\.new)?\b")
REMOTE = {"ssh", "scp", "rsync", "docker"}

DECISION = "hookSpecificOutput"


def emit(decision: str, reason: str) -> None:
    json.dump(
        {
            DECISION: {
                "hookEventName": "PreToolUse",
                "permissionDecision": decision,
                "permissionDecisionReason": reason,
            }
        },
        sys.stdout,
    )
    sys.exit(0)


def words(command: str) -> list[str]:
    """Every word of the command line, quoting honoured where it parses.

    Text from the first `<<` on is data rather than command line: scanning it denied this
    hook's own commit, over a message body naming `cd` and `grep`. A command the lexer
    rejects is split on whitespace, because refusing to look is worse than looking coarsely.
    """
    head = command.split("<<", 1)[0]
    try:
        return shlex.split(head, comments=False)
    except ValueError:
        return head.split()


# Quoting, JSON and shell punctuation ride along on a word, and reading `.env.example"}}'` as a
# different file from `.env.example` denied a safe read of the committed reference.
TRIM = "\"'`,;:)}]([{<>|&= \t\\"


def names_a_secret(tokens: list[str]) -> str | None:
    for token in tokens:
        bare = token.strip(TRIM)
        if ".aws/credentials" in bare:
            return bare
        base = posixpath.basename(bare)
        if base.endswith(".example"):
            continue
        if SECRET_BASENAME.match(base):
            return bare
    return None


def command_words(tokens: list[str]) -> list[str]:
    """The words in command position: the first of the line and of each stage.

    `grep` as an argument to `xargs` is still a read, so the separator set is
    deliberately wide. A word anywhere else is an argument, and reading one as
    a command is what denied this hook's own commit.
    """
    separators = {"&&", "||", "|", ";", "(", ")", "{", "}", "xargs", "sudo", "time", "!"}
    heads: list[str] = []
    expect_command = True
    for index, token in enumerate(tokens):
        if token in separators:
            expect_command = True
            continue
        if expect_command:
            if token == "git" and index + 1 < len(tokens) and tokens[index + 1] == "grep":
                heads.append("git grep")
            else:
                heads.append(token)
            expect_command = False
    return heads


def reader_in(heads: list[str]) -> str | None:
    for head in heads:
        if head == "git grep" or head in READERS:
            return head
    return None


def remote_read(heads: list[str], every: list[str]) -> bool:
    """Whether the command copies a host file here, or runs a reader on the far side.

    The remote command is one quoted string or a heredoc, so each whitespace word is read with
    its quotes trimmed. `ssh host test -s <path>` runs no reader, and it is the proof the rules
    ask for.
    """
    remote = REMOTE.intersection(heads)
    if not remote:
        return False
    if remote & {"scp", "rsync"}:
        return True
    return any(word.strip(TRIM) in READERS for word in every)


def main() -> None:
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError):
        return
    if payload.get("tool_name") != "Bash":
        return
    command = payload.get("tool_input", {}).get("command", "")
    if not command:
        return

    tokens = words(command)
    heads = command_words(tokens)
    # The whole command, heredoc included: `ssh host bash <<'EOF'` is how this repository sends a
    # remote script, so the heredoc body IS the remote command here and must be read.
    every = command.split()
    if remote_read(heads, every) and (found := next((t for t in every if HOST_SECRET.search(t)), None)):
        emit(
            "deny",
            f"`{HOST_SECRET.search(found).group(0)}` holds the host's Postgres password, and "
            "`.claude/rules/security-standards.md` forbids printing it. Prove it exists with "
            "`test -s`, never with a read.",
        )
    reader = reader_in(heads)
    if reader is None:
        return

    secret = names_a_secret(tokens)
    if secret is not None:
        emit(
            "deny",
            f"`{secret}` is a credential file, and `.claude/rules/security-standards.md` forbids "
            "reading one with a shell tool. Read the matching `.example` for key names.",
        )


if __name__ == "__main__":
    main()
