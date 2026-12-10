#!/usr/bin/env python3
"""`/goal-spec`: a goal that lets a turn end only when the saved spec audit allows it.

It reads the saved audit, the base branch and origin, never the chat, and holds a turn with exit 2.

    goal-spec.py start [--base <branch>] [--level merged|pushed] [spec ...]
    goal-spec.py status | clear | check
    goal-spec.py Stop            the hook; the payload arrives on stdin
"""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from datetime import UTC, datetime
from functools import cache
from pathlib import Path
from types import ModuleType
from typing import Any

LEVELS = ("merged", "pushed")
# A goal in one of these is evaluated at every stop. `met` and `cleared` are finished.
LIVE = ("active", "stuck")
# The verdicts after which a turn may end. Every other kind holds it.
ENDS_TURN = ("met", "blocked-asked", "agents-running")

# The stall at which the hook holds once more for a plain report, and the one it lets go at.
STUCK_REPORT = 3
STUCK_RELEASE = 4
STUCK_REASON = (
    "goal-spec: no progress in three stops. "
    "End the turn with a plain report naming each open ID and what blocks it."
)

EXIT_CHOOSE = 3
PROJECTS_ROOT = Path.home() / ".claude" / "projects"


def _load(relative: str, name: str) -> ModuleType:
    """A plain file under `CLAUDE_PROJECT_DIR`, imported by path, once. It enters `sys.modules`
    before it runs, because `@dataclass` reads that namespace while it builds a class."""
    if name in sys.modules:
        return sys.modules[name]
    path = Path(os.environ.get("CLAUDE_PROJECT_DIR", ".")) / relative
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise ImportError(f"goal-spec: cannot import {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def audit_file() -> ModuleType:
    return _load(".claude/skills/spec-audit/audit_file.py", "audit_file")


WORK_STATUS = ".claude/skills/work-status/work_status.py"


def work_status() -> ModuleType:
    """Imported only when a verdict needs the transcript, because parsing one is the slow part."""
    return _load(WORK_STATUS, "work_status")


def has_work_status() -> bool:
    """devbox may carry no work-status skill. Without it, the transcript reads below answer
    empty: no running agents, no last message, no spec mentions. A spec is then named by path."""
    return (Path(os.environ.get("CLAUDE_PROJECT_DIR", ".")) / WORK_STATUS).is_file()


@dataclass(frozen=True, slots=True)
class Verdict:
    kind: str
    open_ids: dict[str, list[str]]
    blocked_ids: dict[str, list[str]]
    notes: dict[str, str]
    reason: str

    @property
    def holds(self) -> bool:
        return self.kind not in ENDS_TURN

    def as_json(self) -> dict[str, Any]:
        return {
            "kind": self.kind,
            "holds": self.holds,
            "open_ids": self.open_ids,
            "blocked_ids": self.blocked_ids,
            "notes": self.notes,
            "reason": self.reason,
        }


def _short(sha: object) -> str:
    return sha[:9] if isinstance(sha, str) and sha else "unknown"


def _names(message: str, rid: str) -> bool:
    """`R1` is named by "R1?" and "R1-R3", and not by "R12"."""
    return re.search(rf"(?<!\w){re.escape(rid)}(?!\w)", message) is not None


def _rows_note(open_ids: list[str], blocked: list[str]) -> str:
    parts = [f"open {', '.join(open_ids)}"] if open_ids else []
    parts += [f"blocked {', '.join(blocked)}"] if blocked else []
    return "; ".join(parts) or "zero open rows"


def _judge(
    goal: dict[str, Any],
    audits: dict[str, dict[str, Any] | None],
    head: str | None,
    in_origin: bool,
    last_message: str,
) -> Verdict:
    af = audit_file()
    base = af.base_of(goal)
    stems: list[str] = list(goal["stems"])
    missing = [stem for stem in stems if audits.get(stem) is None]
    if missing:
        notes = dict.fromkeys(missing, "no audit")
        reason = f"Run /spec-audit {' '.join(missing)}. This hook reads only a saved audit."
        return Verdict("no-audit", {}, {}, notes, reason)
    found: dict[str, dict[str, Any]] = {stem: audits[stem] or {} for stem in stems}
    stale = [stem for stem in stems if af.head_of(found[stem]) != head]
    if stale:
        notes = {
            stem: f"the audit read {af.base_of(found[stem])} at {_short(af.head_of(found[stem]))}, "
            f"{base} is {_short(head)}"
            for stem in stale
        }
        reason = f"{base} moved since the audit. Run /spec-audit {' '.join(stale)} again."
        return Verdict("stale-audit", {}, {}, notes, reason)
    unauthored = [stem for stem in stems if not af.auditor_is_valid(found[stem])]
    if unauthored:
        notes = dict.fromkeys(unauthored, "the audit names no spec-audit agent file")
        reason = f"Only the spec-audit agent writes an audit. Run /spec-audit {' '.join(unauthored)}."
        return Verdict("unauthored-audit", {}, {}, notes, reason)

    open_ids = {stem: ids for stem in stems if (ids := af.open_ids(found[stem]))}
    blocked = {stem: ids for stem in stems if (ids := af.blocked_ids(found[stem]))}
    notes = {stem: _rows_note(open_ids.get(stem, []), blocked.get(stem, [])) for stem in stems}
    every_blocked = [rid for ids in blocked.values() for rid in ids]
    if open_ids:
        reason = (
            "Build the open rows, or mark one blocked with a question. "
            f"Then run /spec-audit {' '.join(open_ids)}."
        )
        return Verdict("open", open_ids, blocked, notes, reason)
    if goal.get("level") == "pushed" and not in_origin:
        kind = "push-owed"
        reason = f"The goal's level is pushed, and origin/{base} does not hold {base}. Push {base}."
    elif every_blocked and not all(_names(last_message, rid) for rid in every_blocked):
        kind = "blocked-unasked"
        reason = f"End the turn with a question to the operator naming each blocked ID: {', '.join(every_blocked)}."
    elif every_blocked:
        kind = "blocked-asked"
        reason = "The last message names every blocked ID, so the question reaches the operator."
    else:
        kind = "met"
        reason = "Every audit shows zero open rows."
    return Verdict(kind, open_ids, blocked, notes, reason)


def evaluate(
    goal: dict[str, Any],
    audits: dict[str, dict[str, Any] | None],
    head: str | None,
    in_origin: bool,
    last_message: str,
    running: int,
) -> Verdict:
    """The verdict for one goal, from values the caller read. It writes nothing.

    The order is the order a builder fixes things in: an audit must exist, read the base's commit,
    and come from the auditor before its rows mean anything. A holding verdict lets the turn end
    while agents still run.
    """
    verdict = _judge(goal, audits, head, in_origin, last_message)
    if not verdict.holds or running <= 0:
        return verdict
    reason = f"{running} agents or background jobs still run. Their notifications wake the session."
    return Verdict("agents-running", verdict.open_ids, verdict.blocked_ids, verdict.notes, reason)


def _git(args: list[str], cwd: Path) -> tuple[int, str]:
    try:
        done = subprocess.run(
            ["git", *args], cwd=cwd, capture_output=True, text=True, check=False, timeout=20
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        return -1, str(error)
    return done.returncode, done.stdout.strip()


def _in_origin(base: str, cwd: Path) -> bool:
    """No fetch: a hook that reaches the network at every stop would stall every turn end."""
    code, _ = _git(["merge-base", "--is-ancestor", base, f"origin/{base}"], cwd)
    return code == 0


def _fingerprint(verdict: Verdict, head: str | None, cwd: Path) -> str:
    """What progress changes: the base's commit, any worktree's HEAD, or the rows the audit reports."""
    _, listing = _git(["worktree", "list", "--porcelain"], cwd)
    heads = sorted(line.split()[1] for line in listing.splitlines() if line.startswith("HEAD "))
    parts = [
        head or "",
        *heads,
        verdict.kind,
        json.dumps(verdict.open_ids, sort_keys=True),
        json.dumps(verdict.blocked_ids, sort_keys=True),
    ]
    return hashlib.sha256("\n".join(parts).encode()).hexdigest()


@dataclass(frozen=True, slots=True)
class Transcript:
    """Where the session's transcript lives, read only when a verdict needs it."""

    session: str
    root: Path
    named: Path | None = None

    def records(self) -> list[dict[str, Any]]:
        return _records(self.session, self.root, self.named)

    def last_assistant_text(self) -> str:
        if not has_work_status():
            return ""
        ws = work_status()
        for record in reversed(self.records()):
            if record.get("type") == "assistant":
                text = ws.text_of((record.get("message") or {}).get("content"))
                if text.strip():
                    return str(text)
        return ""

    def running(self) -> int:
        """Agents and background jobs with no finish notification.

        The subagent directory is not read: `task_rows` adopts an agent file whose spawn it
        never saw as `running`, and such a row never finishes, so it would free every stop.
        """
        if not has_work_status():
            return 0
        ws = work_status()
        return sum(1 for row in ws.task_rows(self.records(), []) if row.state == "running")


@cache
def _records(session: str, root: Path, named: Path | None) -> list[dict[str, Any]]:
    ws = work_status()
    paths = ws.find_transcripts(session, root)
    if not paths and named is not None and named.is_file():
        paths = [named]
    return list(ws.load_records(paths))


def judge(
    goal: dict[str, Any], cwd: Path, transcript: Transcript, last_message: object
) -> tuple[Verdict, str | None]:
    """Read the facts `evaluate` needs, each only when the verdict can depend on it."""
    af = audit_file()
    audits = {stem: af.load_audit(stem, cwd) for stem in goal["stems"]}
    base = af.base_of(goal)
    head = af.branch_commit(base, cwd)
    in_origin = goal.get("level") != "pushed" or _in_origin(base, cwd)
    message = ""
    if any(audit and af.blocked_ids(audit) for audit in audits.values()):
        message = last_message if isinstance(last_message, str) else transcript.last_assistant_text()
    verdict = evaluate(goal, audits, head, in_origin, message, 0)
    if verdict.holds:
        verdict = evaluate(goal, audits, head, in_origin, message, transcript.running())
    return verdict, head


def _is_session(session: object) -> bool:
    """A session id names one file. A separator in it would name a file somewhere else."""
    return isinstance(session, str) and re.fullmatch(r"[\w-]+", session) is not None


def _checked_session(session: object) -> str:
    if not _is_session(session):
        raise SystemExit(f"goal-spec: {session!r} is not a session id; pass --session")
    return str(session)


def _now() -> str:
    return datetime.now(UTC).isoformat(timespec="seconds")


def hold_message(verdict: Verdict) -> str:
    lines = [f"goal-spec: not done ({verdict.kind})"]
    lines += [f"{stem}: {note}" for stem, note in verdict.notes.items()]
    return "\n".join([*lines, verdict.reason])


def stop(payload: dict[str, Any], fallback_session: str | None) -> int:
    session = payload.get("session_id") or fallback_session
    if not _is_session(session):
        return 0
    cwd = Path(payload["cwd"]) if isinstance(payload.get("cwd"), str) else Path.cwd()
    path = audit_file().goal_path(str(session), cwd)
    goal = audit_file().read_json(path)
    if goal is None or goal.get("status") not in LIVE:
        return 0
    try:
        return _stop_on_goal(goal, path, payload, cwd)
    # A crashed hook must not trap the session in a turn it cannot end. `status` shows the error.
    except (Exception, SystemExit) as error:  # noqa: BLE001 - recorded on the goal, then the turn ends
        goal["last_error"] = f"{_now()} {type(error).__name__}: {error}"
        audit_file().write_json(path, goal)
        print(f"goal-spec: the Stop hook failed and let the turn end: {goal['last_error']}", file=sys.stderr)
        return 0


def _stop_on_goal(goal: dict[str, Any], path: Path, payload: dict[str, Any], cwd: Path) -> int:
    """Hold the turn, or let it end, and count the stops that changed nothing. `stop_hook_active`
    is no early return: a held stop sets it on the next turn, so the stall count is the guard."""
    named = payload.get("transcript_path")
    named_path = Path(named) if isinstance(named, str) and named else None
    root = named_path.parent.parent if named_path else PROJECTS_ROOT
    transcript = Transcript(goal["session"], root, named_path)
    verdict, head = judge(goal, cwd, transcript, payload.get("last_assistant_message"))
    goal["last_verdict"] = {**verdict.as_json(), "at": _now()}
    goal["last_error"] = None
    if not verdict.holds:
        if verdict.kind == "met":
            goal["status"] = "met"
        audit_file().write_json(path, goal)
        return 0
    fingerprint = _fingerprint(verdict, head, cwd)
    if fingerprint == goal.get("fingerprint"):
        goal["stalls"] = int(goal.get("stalls") or 0) + 1
    else:
        goal.update(stalls=0, status="active", fingerprint=fingerprint)
    if goal["stalls"] >= STUCK_RELEASE:
        goal.update(stalls=0, status="stuck")
        audit_file().write_json(path, goal)
        return 0
    audit_file().write_json(path, goal)
    print(STUCK_REASON if goal["stalls"] == STUCK_REPORT else hold_message(verdict), file=sys.stderr)
    return 2


def _candidates(session: str, cwd: Path, root: Path) -> list[Path]:
    """The unsettled specs the session named, newest mention first, each once."""
    if not has_work_status():
        return []
    af = audit_file()
    ws = work_status()
    mentions = ws.spec_mentions(ws.load_records(ws.find_transcripts(session, root)))
    found: list[Path] = []
    for named in sorted(mentions, key=lambda each: mentions[each][1], reverse=True):
        spec = af.resolve_spec(named, cwd)
        if spec is not None and spec not in found and af.status_of(spec) not in af.SETTLED:
            found.append(spec)
    return found


def start(args: argparse.Namespace, cwd: Path) -> int:
    af = audit_file()
    session = _checked_session(args.session)
    base_commit = af.branch_commit(args.base, cwd)
    if base_commit is None:
        print(f"goal-spec: the branch {args.base!r} does not resolve", file=sys.stderr)
        return 1
    specs: list[Path] = []
    for arg in args.specs:
        spec = af.resolve_spec(arg, cwd)
        if spec is None:
            print(f"goal-spec: no spec matches {arg!r}", file=sys.stderr)
            return 1
        specs.append(spec)
    if not specs:
        specs = _candidates(session, cwd, args.projects_root)
        if not specs:
            print("goal-spec: this session named no unsettled spec. Pass a spec path.", file=sys.stderr)
            return 1
        if len(specs) > 1:
            for number, spec in enumerate(specs, 1):
                print(f"{number}. {spec}")
            print("goal-spec: several unsettled specs. Ask the operator which to build.", file=sys.stderr)
            return EXIT_CHOOSE
    stems = [af.stem_of(spec) for spec in specs]
    goal = {
        "session": session,
        "specs": [str(spec) for spec in specs],
        "stems": stems,
        "level": args.level,
        "base": args.base,
        "base_commit": base_commit,
        "started_at": _now(),
        "status": "active",
        "stalls": 0,
        "fingerprint": None,
        "last_verdict": None,
        "last_error": None,
    }
    af.write_json(af.goal_path(session, cwd), goal)
    on = "" if args.base == af.DEFAULT_BASE else f" on {args.base}"
    print(
        f"goal-spec active for {', '.join(stems)}{on} at level {args.level}. "
        "The turn ends when the saved audit shows zero open rows."
    )
    return 0


def _goal_or_exit(args: argparse.Namespace, cwd: Path) -> tuple[dict[str, Any], Path]:
    session = _checked_session(args.session)
    path = audit_file().goal_path(session, cwd)
    goal = audit_file().read_json(path)
    if goal is None:
        raise SystemExit(f"goal-spec: no goal for session {session}")
    return goal, path


def _fresh(goal: dict[str, Any], args: argparse.Namespace, cwd: Path) -> Verdict:
    transcript = Transcript(goal["session"], args.projects_root)
    return judge(goal, cwd, transcript, None)[0]


def status(args: argparse.Namespace, cwd: Path) -> int:
    goal, _ = _goal_or_exit(args, cwd)
    last = goal.get("last_verdict") or {}
    verdict = _fresh(goal, args, cwd)
    print(
        f"goal-spec {goal.get('status')} for {', '.join(goal['stems'])} on {audit_file().base_of(goal)} "
        f"at level {goal.get('level')}, "
        f"started {goal.get('started_at')}, stalls {goal.get('stalls')}"
    )
    print(f"last verdict: {last.get('kind', 'none')} at {last.get('at', 'never')}")
    print(f"last error: {goal.get('last_error') or 'none'}")
    print(f"now: {verdict.kind}")
    for stem, note in verdict.notes.items():
        print(f"{stem}: {note}")
    print(verdict.reason)
    return 0


def clear(args: argparse.Namespace, cwd: Path) -> int:
    goal, path = _goal_or_exit(args, cwd)
    goal["status"] = "cleared"
    audit_file().write_json(path, goal)
    print(f"goal-spec cleared for {', '.join(goal['stems'])}.")
    return 0


def check(args: argparse.Namespace, cwd: Path) -> int:
    goal, _ = _goal_or_exit(args, cwd)
    print(json.dumps(_fresh(goal, args, cwd).as_json(), indent=2))
    return 0


def _parser(command: str) -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog=f"goal-spec.py {command}")
    parser.add_argument(
        "--session", default=os.environ.get("CLAUDE_CODE_SESSION_ID") or os.environ.get("CODEX_THREAD_ID")
    )
    parser.add_argument("--projects-root", type=Path, default=PROJECTS_ROOT, help="where transcripts live")
    if command == "start":
        parser.add_argument("--base", default="main", help="the branch the goal is judged on")
        parser.add_argument("--level", choices=LEVELS, default="merged")
        parser.add_argument("specs", nargs="*")
    return parser


COMMANDS = {"start": start, "status": status, "clear": clear, "check": check}


def main(argv: list[str]) -> int:
    command = argv[0] if argv else ""
    if command == "Stop":
        args = _parser(command).parse_args(argv[1:])
        payload = json.load(sys.stdin)
        return stop(payload if isinstance(payload, dict) else {}, args.session)
    if command not in COMMANDS:
        print(f"usage: goal-spec.py {{{','.join([*COMMANDS, 'Stop'])}}} [...]", file=sys.stderr)
        return 2
    # Intermixed, so `start spec-a --level pushed spec-b` reads both specs.
    args = _parser(command).parse_intermixed_args(argv[1:])
    return COMMANDS[command](args, Path.cwd())


if __name__ == "__main__":
    if sys.argv[1:2] != ["Stop"]:
        sys.exit(main(sys.argv[1:]))
    try:
        code = main(sys.argv[1:])
    # Before a goal is read there is no state to record the error in, and the turn must still end.
    except (Exception, SystemExit) as error:  # noqa: BLE001 - printed to stderr, then exit 0
        print(f"goal-spec: the Stop hook failed and let the turn end: {error}", file=sys.stderr)
        code = 0
    sys.exit(code)
