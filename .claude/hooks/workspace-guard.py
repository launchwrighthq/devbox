#!/usr/bin/env python3
"""Refuse Git mutations that overwrite another session's checkout or shared state."""

from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

READ_ONLY = {
    "status",
    "diff",
    "log",
    "show",
    "rev-parse",
    "ls-files",
    "ls-tree",
    "grep",
    "merge-base",
    "show-ref",
    "check-ignore",
    "check-attr",
    "describe",
    "cat-file",
    "for-each-ref",
    "blame",
    "version",
    "help",
    "ls-remote",
    "cherry",
    "rev-list",
}
SEPARATORS = {";", "&&", "||", "|", "&", "(", ")"}


def git(cwd: Path, *args: str) -> str:
    done = subprocess.run(
        ["git", "-C", str(cwd), *args],
        capture_output=True,
        text=True,
        check=True,
        timeout=5,
    )
    return done.stdout.strip()


def checkout(cwd: Path) -> Path:
    return Path(git(cwd, "rev-parse", "--show-toplevel")).resolve()


def common_dir(cwd: Path) -> Path | None:
    """The repository's shared git directory, or None where `cwd` is in no repository."""
    try:
        return Path(git(cwd, "rev-parse", "--path-format=absolute", "--git-common-dir")).resolve()
    except (OSError, subprocess.SubprocessError):
        return None


def protected() -> Path | None:
    """The one repository this guard protects: the devbox checkout that holds this file.

    The release scratch clone and the consumer repositories hold no peer's work, and refusing
    a write there blocked the release skill. `WORKSPACE_GUARD_REPO` names another
    checkout for the portability test, whose repositories are disposable.
    """
    override = os.environ.get("WORKSPACE_GUARD_REPO")
    return common_dir(Path(override) if override else Path(__file__).resolve().parents[2])


def own_checkout(cwd: Path) -> Path | None:
    try:
        return checkout(cwd)
    except (OSError, subprocess.SubprocessError):
        return None


#: `TZ=UTC git ...` put the assignment in command position, and the guard read no git there.
ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")


def commands(command: str, cwd: Path):
    lex = shlex.shlex(command, posix=True, punctuation_chars=";&|()\n")
    lex.whitespace = " \t\r"
    lex.whitespace_split = True
    words: list[str] = []
    for word in [*lex, ";"]:
        if word in SEPARATORS or "\n" in word:
            if words:
                yield words, cwd
                if words[0] == "cd" and len(words) == 2:
                    cwd = (cwd / words[1]).resolve()
            words = []
        else:
            words.append(word)


def git_command(words: list[str], cwd: Path):
    while words and ASSIGNMENT.match(words[0]):
        words = words[1:]
    if not words:
        return None
    if Path(words[0]).name not in ("git", "command", "env", "sudo", "time"):
        return None
    indexes = [i for i, word in enumerate(words) if Path(word).name == "git"]
    if not indexes:
        return None
    args = words[indexes[0] + 1 :]
    while args and args[0].startswith("-"):
        flag = args.pop(0)
        if flag in ("-C", "-c"):
            value = args.pop(0)
            if flag == "-C":
                cwd = (cwd / value).resolve()
            elif value.startswith(("alias.", "core.hooksPath", "receive.denyCurrentBranch")):
                raise ValueError("Do not override Git aliases or landing hooks in an agent command.")
        elif flag.startswith("-C"):
            cwd = (cwd / flag[2:]).resolve()
        elif flag.startswith(("--git-dir", "--work-tree", "--bare", "--namespace")):
            raise ValueError("Use a worktree path with git -C, not an alternate Git directory.")
    return (args, cwd) if args else None


def reason(args: list[str], cwd: Path, own: Path | None) -> str | None:
    sub, *rest = args
    if sub in READ_ONLY:
        return None
    # `symbolic-ref --short HEAD` reads; a second name or `--delete` writes HEAD.
    if sub == "symbolic-ref" and len([x for x in rest if not x.startswith("-")]) <= 1:
        if not any(x in ("-d", "--delete") for x in rest):
            return None
    common = common_dir(cwd)
    if common is None or common != protected():
        return None
    target = checkout(cwd)
    shared = common.parent
    if sub == "stash":
        return "Never stash: every worktree shares the stash stack."
    if sub == "add" and any(
        x in ("-A", "--all", ".", ":/", "*") or (x.startswith("-") and "A" in x) for x in rest
    ):
        return "Stage the named files you changed; never stage the whole checkout."
    if sub == "worktree" and rest and rest[0] == "add":
        values = iter(rest[1:])
        for value in values:
            if value in ("-b", "-B"):
                next(values)
            elif not value.startswith("-"):
                path = (cwd / value).resolve()
                if not path.is_relative_to(shared / ".claude/worktrees"):
                    return "Create worktrees under the shared checkout .claude/worktrees directory."
                return None
        return "Name the new worktree path."
    if sub == "worktree" and (not rest or rest[0] in ("list", "prune")):
        return None
    # A forced worktree removal once deleted another session's live work. Without
    # `--force`, git refuses a worktree with uncommitted changes, and that check is the guard.
    if sub == "worktree" and rest and rest[0] == "remove":
        if any(x in ("-f", "--force") for x in rest):
            return "Never force a worktree removal: it deletes a peer's uncommitted work. Run /branch-audit."
        return None
    if sub == "branch" and not any(x.startswith("-") and any(c in x for c in "fmdDM") for x in rest):
        return None
    # `-d` deletes only a branch merged into HEAD, so git itself refuses to drop unmerged work.
    flags = [x for x in rest if x.startswith("-")]
    if sub == "branch" and flags and all(x in ("-d", "--delete") for x in flags):
        return None
    # A new tag writes one new ref and moves nothing. Moving or deleting one rewrites a release.
    if sub == "tag":
        if any(x in ("-f", "--force", "-d", "--delete") for x in rest):
            return "Never move or delete a tag: it names a published release."
        return None
    # `remote add` and `set-url` rewrite the shared config: one wrong URL pushes every session's
    # work to the wrong repository. Only the listing forms read.
    # The forms are an allowlist: `remote -v add` puts the write after a read flag.
    if sub == "remote":
        words = [x for x in rest if x not in ("-v", "--verbose")]
        if not words:
            return None
        if words[0] in ("show", "get-url") and all(
            not x.startswith("-") or x in ("-n", "--push", "--all") for x in words[1:]
        ):
            return None
        return "Do not change shared remotes from an agent command."
    # A plain fetch writes remote-tracking refs only. An explicit refspec can write a local
    # branch that a peer's worktree holds, and `--upload-pack` runs a command of its choice.
    # git accepts any unique prefix of a long option and `-u` for it, so the options are an
    # allowlist and every argument that is not an option must be a plain remote name.
    if sub == "fetch":
        allowed = {"--prune", "-p", "--tags", "-t", "--all", "--quiet", "-q", "--dry-run", "--no-tags"}
        for x in rest:
            if x.startswith("-"):
                if x not in allowed:
                    return f"Fetch with {x} is refused; use a plain fetch of a remote."
            elif not re.fullmatch(r"[A-Za-z0-9._-]+", x):
                return "Fetch without a refspec; it must not write a local branch."
        return None
    if sub == "config":
        if any(x in rest for x in ("--get", "--get-all", "--list", "-l", "--get-regexp")):
            return None
        return "Do not change shared Git configuration from an agent command."
    if sub == "update-ref" or (sub == "branch" and any(x in rest for x in ("-f", "-M", "--force"))):
        return "Never move a branch ref alone. Use the land skill from your worktree."
    if sub == "push" and any(x in rest for x in (".", str(shared))):
        return "Use the land skill for local main; do not push into a checkout by hand."
    # A push writes no checkout, so it is judged on its refs alone. Each of these publishes a
    # peer's half-built branch, and `--mirror` also deletes remote refs this clone lacks.
    if sub == "push":
        if any(x in ("--all", "--mirror", "--tags") for x in rest):
            return "Push named refs only: never --all, --mirror or --tags."
        return None
    # The land form. `merge --ff-only` writes the shared checkout's ref, index and files in one
    # operation, and refuses when a file it writes is dirty there. devbox has no push-to-checkout
    # hook, so this is the one way a worktree's branch reaches local main.
    if sub == "merge" and "--ff-only" in rest and target == shared:
        return None
    # A session in the shared checkout may still commit there. One commits to main that way
    # today, and settings.json hooks reach a running session, so refusing `target == shared`
    # would stop it mid-task. peer-sessions.md asks for a worktree; this line does not enforce it.
    if target != own:
        return "Mutate only your own worktree. Use the land skill to update local main."
    if sub in ("restore", "checkout", "clean") and any(
        (cwd / path).is_dir() for path in rest if not path.startswith("-")
    ):
        return "Restore only named files you own, never a directory."
    return None


def check(payload: dict) -> str | None:
    if payload.get("tool_name") != "Bash":
        return None
    fields = payload.get("tool_input") or {}
    command = fields.get("command", "")
    cwd = Path(fields.get("workdir") or payload.get("cwd") or Path.cwd()).resolve()
    for words, at in commands(command, cwd):
        parsed = git_command(words, at)
        if (
            parsed
            and parsed[0][0] not in READ_ONLY
            and (denied := reason(parsed[0], parsed[1], own_checkout(cwd)))
        ):
            return denied
        while words and ASSIGNMENT.match(words[0]):
            words = words[1:]
        if words and Path(words[0]).name in ("bash", "sh") and "-c" in words:
            nested = {**payload, "tool_input": {"command": words[words.index("-c") + 1], "workdir": str(at)}}
            if denied := check(nested):
                return denied
    return None


def main() -> int:
    try:
        denied = check(json.load(sys.stdin))
    except (ValueError, IndexError, StopIteration, OSError, subprocess.SubprocessError) as error:
        denied = f"Cannot check Git workspace ownership: {error}"
    if denied:
        print(
            json.dumps(
                {
                    "hookSpecificOutput": {
                        "hookEventName": "PreToolUse",
                        "permissionDecision": "deny",
                        "permissionDecisionReason": denied,
                    }
                }
            )
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
