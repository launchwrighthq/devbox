"""The git repository that holds a spec folder.

A spec folder can sit in a nested git repository inside the project checkout, such as private
notes at `private/specs` that the project ignores. A worktree reaches that repository through a
link at the same path. Each git command on a spec file runs in the repository that holds the
file, and a public clone without the nested repository has no such spec folder.
"""

from __future__ import annotations

import os
import subprocess
from dataclasses import dataclass
from pathlib import Path

from agent_harness import HarnessError, config
from agent_harness.spec.layout import Layout, from_config


@dataclass(frozen=True)
class Repo:
    """Where git runs for a spec folder, and the path of that place from the project root.

    `prefix` is empty for the project repository, whose git runs at the project root.
    """

    cwd: Path
    prefix: str = ""

    @property
    def nested(self) -> bool:
        return bool(self.prefix)

    def project_path(self, name: str) -> str:
        """A path that git printed in `cwd`, as a path from the project root."""
        return f"{self.prefix}/{name}" if self.prefix else name

    def own_path(self, path: str) -> str | None:
        """A path from the project root as a path in this repository, or None outside it."""
        if not self.prefix:
            return path
        if path == self.prefix:
            return "."
        head = f"{self.prefix}/"
        return path[len(head) :] if path.startswith(head) else None


def nearest_folder(path: Path) -> Path:
    """`path` when it is a folder, else its nearest parent folder that exists."""
    folder = path
    while not folder.is_dir() and folder.parent != folder:
        folder = folder.parent
    return folder


def toplevel(folder: Path) -> Path | None:
    """The top folder of the git checkout that holds `folder`, or None outside git."""
    try:
        done = subprocess.run(
            ["git", "-C", str(folder), "rev-parse", "--show-toplevel"],
            capture_output=True,
            text=True,
            check=False,
        )
    except FileNotFoundError as error:
        raise HarnessError("git is not installed; the spec tools need it") from error
    top = done.stdout.strip()
    return Path(top).resolve() if done.returncode == 0 and top else None


def repo_of(root: Path, path: str) -> Repo:
    """The repository that holds the project path `path`, or its nearest folder that exists."""
    folder = nearest_folder(root / path)
    top = toplevel(folder)
    own = Path(os.path.realpath(root))
    if top is None or own.is_relative_to(top):
        return Repo(root)
    in_project = os.path.relpath(folder, root)
    in_repo = os.path.relpath(os.path.realpath(folder), top)
    if in_repo == ".":
        return Repo(top, in_project)
    if in_project.endswith(f"/{in_repo}"):
        return Repo(top, in_project[: -len(in_repo) - 1])
    raise HarnessError(
        f"{path}: its repository {top} does not sit at one folder of the project {root}. "
        "Link the top folder of that repository into the project."
    )


def absent_dirs(root: Path, layout: Layout) -> list[str]:
    """The configured spec folders with no folder on disk, as in a clone without its notes."""
    return [folder for folder in layout.dirs if not (root / folder).is_dir()]


def nested_repos(root: Path, layout: Layout) -> list[Repo]:
    """Each nested repository that holds a configured spec folder, once, in config order."""
    found: list[Repo] = []
    for folder in layout.dirs:
        if (root / folder).is_dir():
            repo = repo_of(root, folder)
            if repo.nested and repo not in found:
                found.append(repo)
    return found


def configures(project: Path, inner: Path) -> bool:
    """Whether a spec folder of the project at `project` lies in the repository at `inner`."""
    try:
        dirs = from_config(config.load(project)).dirs
    except HarnessError:
        return False
    return any(Path(os.path.realpath(project / d)).is_relative_to(inner) for d in dirs)


def project_root(start: Path | None = None) -> Path:
    """The project root of `config.find_root`. A nested spec repository with no config of its
    own gives the project above it whose spec folder it holds."""
    root = config.find_root(start)
    named = start is None and os.environ.get(config.ROOT_ENV)
    if named or (root / config.CONFIG_FILE).is_file() or root.parent == root:
        return root
    outer = toplevel(root.parent)
    if outer is not None and configures(outer, root.resolve()):
        return outer
    return root
