"""Rewrite the `Status:` of a spec, and move a settled spec into its `archive/` folder.

    ah spec restate <file> '<status text without "Status:">' [--archive]

Only the first `Status:` token that starts in the first 4000 characters changes, the window of
every status reader. On an HTML page the value ends at the earliest closing mark, which stays.

`--archive` takes a settled status only, and refuses a file in the archive and a QA report. git
runs in the repository of the file, which can be a nested one. A dry run of `git mv` comes first,
so a refused move leaves the file as it was. The status is staged before `git mv`, which carries
the index copy. Then it prints the `ah spec repoint` command for the old path.
"""

from __future__ import annotations

import argparse
import os
import subprocess
from pathlib import Path

from agent_harness import HarnessError
from agent_harness.spec import layout, repos, store

# What the status sits inside on a hand-written HTML page. The earliest one after the token ends
# the value, and the rest of the line is markup to keep.
CLOSERS = ("</span>", "-->", "&middot;", "</p>")
WINDOW = 4000
TOKEN = "Status:"


def status_line(lines: list[str]) -> int | None:
    """The index of the first line whose `Status:` token starts inside the window."""
    offset = 0
    for index, line in enumerate(lines):
        if offset >= WINDOW:
            return None
        at = line.find(TOKEN)
        if at != -1:
            return index if offset + at < WINDOW else None
        offset += len(line) + 1
    return None


def value_end(line: str, at: int) -> int:
    """Where the status value that starts at `at` ends: the earliest closer, else the line end."""
    ends = [end for end in (line.find(closer, at) for closer in CLOSERS) if end != -1]
    return min(ends, default=len(line))


def value_of(line: str) -> str:
    """The status text of a line, without the token, the bold marks and the closer."""
    at = line.index(TOKEN)
    return line[at + len(TOKEN) : value_end(line, at)].strip(" *")


def restate_line(line: str, status: str) -> str:
    at = line.index(TOKEN)
    end = value_end(line, at)
    tail = ""
    if end < len(line):
        # Keep the space before the mark, so `<!-- Status: draft -->` keeps its shape.
        gap = " " if end > at and line[end - 1].isspace() else ""
        tail = gap + line[end:]
    return f"{line[:at]}{TOKEN} {status}{tail}"


def restate_text(text: str, status: str) -> str:
    """`text` with its first `Status:` value in the first `WINDOW` characters set to `status`."""
    lines = text.split("\n")
    hit = status_line(lines)
    if hit is None:
        raise HarnessError(f"no {TOKEN} line in the first {WINDOW} characters")
    lines[hit] = restate_line(lines[hit], status)
    return "\n".join(lines)


def refuse_unless_archivable(path: Path, status: str, archive: str) -> None:
    if path.parent.name == archive:
        raise HarnessError(f"{path} is already in {archive}/")
    word = (status.split() or [""])[0].lower()
    if word not in store.SETTLED:
        settled = ", ".join(store.SETTLED)
        raise HarnessError(f"--archive takes a settled status ({settled}), not {word!r}")


def refuse_qa_report(path: Path, root: Path, where: layout.Layout) -> None:
    full = path.resolve()
    inside = full.is_relative_to(root.resolve())
    domain = where.domain_at((full.relative_to(root.resolve()) if inside else full).as_posix())
    if domain is not None and not domain.settles:
        raise HarnessError(
            f"{path}: {domain.dir}/ holds QA reports, which are never archived. "
            "Delete a report that is done."
        )


def git_write(folder: Path, args: list[str]) -> None:
    """Run git in `folder`, so it acts in the repository that holds the spec."""
    done = subprocess.run(
        ["git", "-C", str(folder), *args], capture_output=True, text=True, check=False
    )
    if done.returncode != 0:
        raise HarnessError(f"git {' '.join(args)} failed in {folder}: {done.stderr.strip()}")


def check_move(path: Path, archive: str) -> None:
    """Refuse a move that `git mv` would refuse, before the status changes.

    A dry run needs the archive folder, so a folder this check made goes again on a refusal.
    """
    folder = path.parent / archive
    made = not folder.exists()
    folder.mkdir(parents=True, exist_ok=True)
    try:
        git_write(path.parent, ["mv", "--dry-run", path.name, f"{archive}/{path.name}"])
    except HarnessError:
        if made and not any(folder.iterdir()):
            folder.rmdir()
        raise


def project_path(root: Path, path: Path) -> str:
    """`path` from the project root. A link into a nested repository keeps its project path."""
    for base, full in ((root, Path(os.path.abspath(path))), (root.resolve(), path.resolve())):
        if full.is_relative_to(base):
            return full.relative_to(base).as_posix()
    return path.resolve().as_posix()


def archive_spec(root: Path, path: Path, archive: str) -> None:
    git_write(path.parent, ["add", "--", path.name])
    git_write(path.parent, ["mv", path.name, f"{archive}/{path.name}"])
    old = project_path(root, path)
    new = project_path(root, path.parent / archive / path.name)
    print(f"archived {new}")
    top = repos.toplevel(path.parent)
    if top is not None and not root.resolve().is_relative_to(top):
        print(f"The spec sits in the repository {top}: commit the move there.")
    print(f"Repoint its references: ah spec repoint {old} {new} --apply")


def main(argv: list[str]) -> int:
    doc = (__doc__ or "").splitlines()[0]
    parser = argparse.ArgumentParser(prog="ah spec restate", description=doc)
    parser.add_argument("file")
    parser.add_argument("status", help='the new status text, without "Status:"')
    parser.add_argument("--archive", action="store_true", help="git mv the file into archive/")
    args = parser.parse_args(argv)
    path = Path(args.file)
    root = repos.project_root()
    where = layout.for_root(root)
    archive = where.archive
    if args.archive:
        refuse_qa_report(path, root, where)
        refuse_unless_archivable(path, args.status, archive)
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as error:
        raise HarnessError(f"{path}: {error.strerror or error}") from error
    try:
        restated = restate_text(text, args.status)
    except HarnessError as error:
        raise HarnessError(f"{path}: {error}") from error
    if args.archive:
        check_move(path, archive)
    path.write_text(restated, encoding="utf-8")
    if not args.archive:
        print(f"restated {path}")
        return 0
    archive_spec(root, path, archive)
    return 0
