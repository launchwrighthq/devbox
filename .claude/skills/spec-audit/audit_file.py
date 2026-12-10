"""The one reader and writer of a saved spec audit.

`spec_audit.py` writes, the `goal-spec` Stop hook decides, and `work_status.py` counts open
rows. All import this file, so none can disagree about what a state means or where a file
lives. The files live beside the MAIN checkout: the Stop hook runs from `CLAUDE_PROJECT_DIR`,
while an auditor may run from any worktree.
`AGENT_STATE_DIR` overrides the location, which is what the tests set.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

# A row in one of these still owes work, whatever else the audit says.
OPEN_STATES = ("partly", "missing", "branch-only", "uncommitted")
# Owes the operator an answer, not a build. It ends a turn only once the question is asked.
BLOCKED = "blocked"
CLOSED_STATES = ("done", "deferred-by-operator")
STATES = (*CLOSED_STATES, *OPEN_STATES, BLOCKED)

# The Agent description every auditor spawn starts with. Its subagent `meta.json` carries it,
# and a hand-written audit file has no such agent behind it.
AUDITOR_PREFIX = "spec-audit"


def _git(args: list[str], cwd: Path | None) -> str | None:
    try:
        done = subprocess.run(
            ["git", *args], cwd=cwd, capture_output=True, text=True, check=False, timeout=20
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    return done.stdout.strip() if done.returncode == 0 else None


def state_dir(cwd: Path | None = None) -> Path:
    """`AGENT_STATE_DIR`, else `.claude/state` in the checkout that owns the git directory."""
    override = os.environ.get("AGENT_STATE_DIR")
    if override:
        return Path(override)
    common = _git(["rev-parse", "--path-format=absolute", "--git-common-dir"], cwd)
    if common is None:
        raise SystemExit("audit_file: not inside a git checkout, and AGENT_STATE_DIR is unset")
    return Path(common).parent / ".claude" / "state"


# The branch a goal or an audit judges when it names none, as every record before `base` did.
DEFAULT_BASE = "main"


def branch_commit(branch: str, cwd: Path | None = None) -> str | None:
    return _git(["rev-parse", "--verify", "--quiet", f"{branch}^{{commit}}"], cwd)


def base_of(record: dict[str, Any] | None) -> str:
    return str((record or {}).get("base") or DEFAULT_BASE)


def head_of(record: dict[str, Any]) -> str | None:
    """The commit of its base an audit read. A record saved before `head` has `main_commit`."""
    return record.get("head") or record.get("main_commit")


def stem_of(spec: str | Path) -> str:
    return Path(spec).stem


# The settled words of `.claude/rules/spec-format.md`. A status in it means the spec owes no work.
SETTLED = ("implemented", "superseded-by", "abandoned", "answered")
SPEC_DIRS = ("docs/specs",)
# The window and the spelling `spec-reconcile` reads a status with; older specs bold it.
STATUS_RE = re.compile(r"\bStatus:?\**\s*([a-z-]+)", re.IGNORECASE)


def status_of(spec: Path) -> str | None:
    try:
        head = spec.read_bytes()[:4000].decode("utf-8", errors="replace")
    except OSError:
        return None
    found = STATUS_RE.search(head)
    return found.group(1).lower() if found else None


def checkout_roots(cwd: Path | None = None) -> list[Path]:
    """This checkout first, then the main one: a spec may sit untracked in either."""
    roots = [Path(top)] if (top := _git(["rev-parse", "--show-toplevel"], cwd)) else []
    common = _git(["rev-parse", "--path-format=absolute", "--git-common-dir"], cwd)
    if common and Path(common).parent not in roots:
        roots.append(Path(common).parent)
    return roots


def resolve_spec(arg: str, cwd: Path | None = None) -> Path | None:
    """A path as given, else a stem or basename looked up in each checkout's spec folders."""
    given = Path(arg).expanduser()
    if not given.is_absolute():
        given = (cwd or Path.cwd()) / given
    if given.is_file():
        return given.resolve()
    name = Path(arg).name
    names = [name] if Path(name).suffix in (".md", ".html") else [f"{name}.md", f"{name}.html"]
    for root in checkout_roots(cwd):
        for folder in SPEC_DIRS:
            for candidate in names:
                if (root / folder / candidate).is_file():
                    return root / folder / candidate
    return None


def audit_path(stem: str, cwd: Path | None = None) -> Path:
    return state_dir(cwd) / "spec-audit" / f"{stem}.json"


def goal_path(session: str, cwd: Path | None = None) -> Path:
    return state_dir(cwd) / "goal-spec" / f"{session}.json"


def read_json(path: Path) -> dict[str, Any] | None:
    try:
        loaded = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None
    except (OSError, json.JSONDecodeError) as error:
        raise SystemExit(f"audit_file: {path} is unreadable: {error}") from error
    return loaded if isinstance(loaded, dict) else None


def write_json(path: Path, data: dict[str, Any]) -> Path:
    """Write atomically, so the Stop hook never reads half a file."""
    path.parent.mkdir(parents=True, exist_ok=True)
    partial = path.with_suffix(".json.partial")
    partial.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    partial.replace(path)
    return path


def load_audit(stem: str, cwd: Path | None = None) -> dict[str, Any] | None:
    return read_json(audit_path(stem, cwd))


def normalise_rows(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Refuse a row no reader could act on, and turn an unquoted deferral into `missing`.

    Only the operator defers. A deferral the auditor cannot quote the operator for is an
    agent's decision, which is the loss this whole mechanism exists to stop.
    """
    seen: set[str] = set()
    out: list[dict[str, Any]] = []
    for row in rows:
        rid, state = str(row.get("id", "")).strip(), row.get("state")
        if not rid or not str(row.get("requirement", "")).strip():
            raise ValueError(f"a row needs an id and a requirement: {row!r}")
        if rid in seen:
            raise ValueError(f"row id {rid} appears twice")
        if state not in STATES:
            raise ValueError(f"row {rid}: state {state!r} is not one of {', '.join(STATES)}")
        if state == BLOCKED and not str(row.get("question", "")).strip():
            raise ValueError(f"row {rid}: a blocked row names the question for the operator")
        fixed = dict(row)
        if state == "deferred-by-operator" and not str(row.get("quote", "")).strip():
            fixed["state"] = "missing"
            fixed["evidence"] = f"{row.get('evidence', '')} (deferral has no operator quote)".strip()
        seen.add(rid)
        out.append(fixed)
    return out


def open_ids(audit: dict[str, Any]) -> list[str]:
    return [r["id"] for r in audit.get("rows", []) if r.get("state") in OPEN_STATES]


def blocked_ids(audit: dict[str, Any]) -> list[str]:
    return [r["id"] for r in audit.get("rows", []) if r.get("state") == BLOCKED]


def write_audit(audit: dict[str, Any], cwd: Path | None = None) -> Path:
    audit = {**audit, "rows": normalise_rows(list(audit.get("rows", [])))}
    audit.setdefault("audited_at", datetime.now(UTC).isoformat(timespec="seconds"))
    return write_json(audit_path(audit["stem"], cwd), audit)


def auditor_is_valid(audit: dict[str, Any]) -> bool:
    """A Claude auditor marker backs these rows."""
    raw = audit.get("auditor")
    if not raw:
        return False
    try:
        meta = json.loads(Path(raw).read_text())
    except (OSError, ValueError):
        return False
    return isinstance(meta, dict) and str(meta.get("description", "")).lower().startswith(AUDITOR_PREFIX)
