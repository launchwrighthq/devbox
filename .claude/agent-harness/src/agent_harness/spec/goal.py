"""`/lw-goal-spec`: a goal that lets a turn end only when the saved spec audit allows it.

It reads the saved audit, git and the transcript records, and holds a turn with exit 2. Each set of
waiting rows gets a budget of holds. A goal that spends it parks until an audit shows fewer rows.

    ah spec goal start [--base <branch>] [--level merged|pushed] [--codex] [spec ...]
    ah spec goal status | clear | check
    hooks/goal-spec.py Stop       the Stop hook; the payload arrives on stdin

The base branch defaults to `harness.baseBranch`. The goal and the audits live in the spec store.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from functools import cache
from pathlib import Path
from typing import Any

from agent_harness import config
from agent_harness.spec import layout, store
from agent_harness.spec.audit import requirement_rows
from agent_harness.work import status as ws

LEVELS = ("merged", "pushed")
# The level rungs of a Done means row, lowest first. A missing or unknown level ranks as merged.
RUNGS = ("built", "merged", "pushed", "deployed", "proven")
DEFAULT_RUNG = "merged"
# A goal in one of these is judged at every stop. `met` and `cleared` are finished.
LIVE = ("active", "parked")
# The verdicts after which a turn may end. Every other kind holds it.
ENDS_TURN = ("met", "blocked-asked", "agents-running", "review-capped")

# Work holds per waiting set, then one report hold, then the goal parks.
SET_BUDGET = 8
# Holds per goal in total, report holds included.
HOLD_CAP = 30
# A goal whose waiting set did not shrink for this long parks at its next holding stop.
IDLE_AFTER = timedelta(hours=48)
# The waiting items of a verdict that has no audit rows yet, per kind.
PLACEHOLDERS = {"no-audit": "no-audit", "unauthored-audit": "unauthored"}
# Verdicts that name the next step, not the rows that wait: another session's commit can give
# one, so they never count as progress and never wake a parked goal.
GATES = ("stale-audit", "review-owed", "review-unverified", "push-owed")
# How Claude Code writes the output of a Stop hook that held a turn into the transcript.
FEEDBACK_LEAD = "Stop hook feedback"
FEEDBACK_MARK = "goal-spec:"

EXIT_CHOOSE = 3
PROJECTS_ROOT = Path.home() / ".claude" / "projects"
CODEX_RUNNER = "python3 .claude/agent-harness/bin/ah spec codex run"


def _spec_re(cwd: Path) -> re.Pattern[str]:
    """The spec paths of the repository that holds `cwd`, as a transcript writes them."""
    return layout.for_root(config.find_root(cwd)).mention_re()


@dataclass(frozen=True, slots=True)
class Verdict:
    kind: str
    open_ids: dict[str, list[str]]
    blocked_ids: dict[str, list[str]]
    notes: dict[str, str]
    reason: str
    # The open blocking Codex finding IDs per spec, for a `review-rejected` or `review-capped` one.
    findings: dict[str, list[str]] = field(default_factory=dict)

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
            "findings": self.findings,
        }


def _short(sha: object) -> str:
    return sha[:9] if isinstance(sha, str) and sha else "unknown"


def _names(message: str, rid: str) -> bool:
    """`R1` is named by "R1?" and "R1-R3", and not by "R12"."""
    return re.search(rf"(?<!\w){re.escape(rid)}(?!\w)", message) is not None


def _rung(level: object) -> str:
    word = str(level or "").strip().strip("`").strip().lower()
    return word if word in RUNGS else DEFAULT_RUNG


def _rows_note(open_ids: list[str], blocked: list[str], above: dict[str, str]) -> str:
    parts = [f"open {', '.join(open_ids)}"] if open_ids else []
    parts += [f"blocked {', '.join(blocked)}"] if blocked else []
    parts += [f"{rid} waits on the operator (level {level})" for rid, level in above.items()]
    return "; ".join(parts) or "zero open rows"


@dataclass(frozen=True, slots=True)
class Rows:
    """The rows of every audit: open at or below the goal level, and the rest that wait."""

    open_ids: dict[str, list[str]]
    blocked: dict[str, list[str]]
    notes: dict[str, str]


def _rows(
    goal: dict[str, Any],
    found: dict[str, dict[str, Any]],
    levels: dict[str, dict[str, str]],
    stale: dict[str, str],
) -> Rows:
    """An open row above the goal level joins the blocked rows: only the operator can close it."""
    ceiling = RUNGS.index(_rung(goal.get("level")))
    open_ids: dict[str, list[str]] = {}
    blocked: dict[str, list[str]] = {}
    notes: dict[str, str] = {}
    for stem in goal["stems"]:
        row_levels = levels.get(stem, {})
        above: dict[str, str] = {}
        here: list[str] = []
        for rid in store.open_ids(found[stem]):
            rung = _rung(row_levels.get(rid))
            if RUNGS.index(rung) > ceiling:
                above[rid] = rung
            else:
                here.append(rid)
        asked = store.blocked_ids(found[stem])
        if here:
            open_ids[stem] = here
        if asked or above:
            blocked[stem] = [*asked, *above]
        note = _rows_note(here, asked, above)
        notes[stem] = f"{note}; {stale[stem]}" if stem in stale else note
    return Rows(open_ids, blocked, notes)


def _review_gate(
    goal: dict[str, Any],
    reviews: dict[str, dict[str, Any] | None],
    head: str | None,
    blocked: dict[str, list[str]],
    notes: dict[str, str],
) -> Verdict | None:
    """What a `--codex` goal still waits on from Codex, None once every review approves the base
    branch, and at the pass cap the verdict that hands the findings to the operator."""
    stems: list[str] = list(goal["stems"])
    found = {stem: reviews.get(stem) or {} for stem in stems}

    def noted(said: dict[str, str]) -> dict[str, str]:
        return {
            stem: f"{note}; {said[stem]}" if stem in said else note for stem, note in notes.items()
        }

    owed = [stem for stem in stems if store.head_of(found[stem]) != head]
    if owed:
        said = {
            stem: f"the Codex review read {store.base_of(found[stem])} "
            f"at {_short(store.head_of(found[stem]))}"
            if found[stem]
            else "no Codex review"
            for stem in owed
        }
        reason = (
            f"Run `{CODEX_RUNNER} <spec>` as a background job, once for each of: {', '.join(owed)}."
        )
        return Verdict("review-owed", {}, blocked, noted(said), reason)
    unverified = [stem for stem in stems if not store.review_is_valid(found[stem])]
    if unverified:
        said = dict.fromkeys(unverified, "no codex exec session of this commit gave this review")
        reason = (
            f"Only a Codex run writes a review. Run `{CODEX_RUNNER}` for {', '.join(unverified)}."
        )
        return Verdict("review-unverified", {}, blocked, noted(said), reason)
    rejected = {
        stem: store.open_blocking_ids(found[stem])
        for stem in stems
        if found[stem].get("verdict") != store.APPROVED
    }
    if rejected:
        said = {
            stem: f"Codex open blocking {', '.join(ids) or 'none named'}"
            for stem, ids in rejected.items()
        }
        if all(store.at_the_cap(found[stem]) for stem in rejected):
            named = "; ".join(
                f"{stem} {', '.join(ids) or 'none named'}" for stem, ids in rejected.items()
            )
            reason = (
                f"The Codex review reached the {store.PASS_CAP}-pass cap, "
                f"still open blocking: {named}. "
                "The operator decides whether each one is worth another pass."
            )
            return Verdict("review-capped", {}, blocked, noted(said), reason, rejected)
        reason = (
            "Fix each open blocking finding, merge, run /lw-spec-audit, "
            "then run the Codex review again. "
            "Dispute a finding with --reply <file>."
        )
        return Verdict("review-rejected", {}, blocked, noted(said), reason, rejected)
    return None


def _judge(
    goal: dict[str, Any],
    audits: dict[str, dict[str, Any] | None],
    head: str | None,
    in_origin: bool,
    last_message: str,
    reviews: dict[str, dict[str, Any] | None],
    moved: frozenset[str] = frozenset(),
    levels: dict[str, dict[str, str]] | None = None,
) -> Verdict:
    stems: list[str] = list(goal["stems"])
    missing = [stem for stem in stems if audits.get(stem) is None]
    if missing:
        notes = dict.fromkeys(missing, "no audit")
        reason = f"Run /lw-spec-audit {' '.join(missing)}. This hook reads only a saved audit."
        return Verdict("no-audit", {}, {}, notes, reason)
    found: dict[str, dict[str, Any]] = {stem: audits[stem] or {} for stem in stems}
    unauthored = [stem for stem in stems if not store.auditor_is_valid(found[stem])]
    if unauthored:
        notes = dict.fromkeys(unauthored, "the audit names no spec-audit agent file")
        reason = (
            f"Only the spec-audit agent writes an audit. Run /lw-spec-audit {' '.join(unauthored)}."
        )
        return Verdict("unauthored-audit", {}, {}, notes, reason)
    stale = {
        stem: "the audit read an older base commit"
        if store.head_of(found[stem]) != head
        else "the spec has a newer commit than the audit"
        for stem in stems
        if store.head_of(found[stem]) != head or stem in moved
    }
    rows = _rows(goal, found, levels or {}, stale)
    if rows.open_ids:
        reason = (
            "Build the open rows, or mark one blocked with a question. "
            f"Then run /lw-spec-audit {' '.join(rows.open_ids)}."
        )
        return Verdict("open", rows.open_ids, rows.blocked, rows.notes, reason)
    if stale and not rows.blocked:
        return _stale_verdict(goal, found, head, list(stale), moved)
    if not stale and goal.get("codex"):
        review = _review_gate(goal, reviews, head, rows.blocked, rows.notes)
        if review:
            return review
    base = store.base_of(goal)
    if not stale and goal.get("level") == "pushed" and not in_origin:
        reason = f"The goal's level is pushed, and origin/{base} does not hold {base}. Push {base}."
        return Verdict("push-owed", {}, rows.blocked, rows.notes, reason)
    return _blocked_or_met(rows, last_message)


def _stale_verdict(
    goal: dict[str, Any],
    found: dict[str, dict[str, Any]],
    head: str | None,
    stale: list[str],
    moved: frozenset[str],
) -> Verdict:
    """No row waits, so only a fresh audit can show that the goal is finished."""
    base = store.base_of(goal)
    notes = {
        stem: f"the audit read {store.base_of(found[stem])} "
        f"at {_short(store.head_of(found[stem]))}, "
        + (
            f"{base} is {_short(head)}"
            if store.head_of(found[stem]) != head
            else "and the spec has a newer commit in its own repository"
        )
        for stem in stale
    }
    what = f"{base} or a spec" if moved & set(stale) else base
    reason = f"{what} moved since the audit. Run /lw-spec-audit {' '.join(stale)} again."
    return Verdict("stale-audit", {}, {}, notes, reason)


def _blocked_or_met(rows: Rows, last_message: str) -> Verdict:
    every_blocked = [rid for ids in rows.blocked.values() for rid in ids]
    if every_blocked and not all(_names(last_message, rid) for rid in every_blocked):
        kind = "blocked-unasked"
        reason = (
            "End the turn with a question to the operator naming each blocked ID: "
            f"{', '.join(every_blocked)}."
        )
    elif every_blocked:
        kind = "blocked-asked"
        reason = "The last message names every blocked ID, so the question reaches the operator."
    else:
        kind = "met"
        reason = "Every audit shows zero open rows."
    return Verdict(kind, {}, rows.blocked, rows.notes, reason)


def evaluate(
    goal: dict[str, Any],
    audits: dict[str, dict[str, Any] | None],
    head: str | None,
    in_origin: bool,
    last_message: str,
    running: int,
    reviews: dict[str, dict[str, Any] | None] | None = None,
    moved: frozenset[str] = frozenset(),
    levels: dict[str, dict[str, str]] | None = None,
) -> Verdict:
    """The verdict for one goal, from values the caller read. It writes nothing.

    The order is the order a builder fixes things in: an audit must exist and come from the
    auditor before its rows mean anything. Open rows hold even when the audit read an older base
    commit, because a fresh audit cannot close a row that nobody built. With no waiting row, a
    stale audit must be done again before Codex, a push or the end. `levels` maps a stem to the
    level of each Done means row. A holding verdict lets the turn end while agents still run.
    """
    verdict = _judge(goal, audits, head, in_origin, last_message, reviews or {}, moved, levels)
    if not verdict.holds or running <= 0:
        return verdict
    reason = f"{running} agents or background jobs still run. Their notifications wake the session."
    return Verdict(
        "agents-running",
        verdict.open_ids,
        verdict.blocked_ids,
        verdict.notes,
        reason,
        verdict.findings,
    )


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


def waiting_set(verdict: Verdict) -> list[str]:
    """What the goal still waits on, as sorted `<stem>:<row id>` and `<stem>:codex:<id>` items.

    Commits do not count: a commit of another session changes nothing that the goal owes.
    """
    if verdict.kind in PLACEHOLDERS:
        return sorted(f"{stem}:{PLACEHOLDERS[verdict.kind]}" for stem in verdict.notes)
    items = {
        f"{stem}:{rid}"
        for part in (verdict.open_ids, verdict.blocked_ids)
        for stem, ids in part.items()
        for rid in ids
    }
    items |= {f"{stem}:codex:{fid}" for stem, ids in verdict.findings.items() for fid in ids}
    return sorted(items)


def _is_placeholder(item: str) -> bool:
    return item.rsplit(":", 1)[-1] in PLACEHOLDERS.values()


def _is_progress(best: list[str], waiting: list[str]) -> bool:
    """A strict subset of the smallest set seen, or the first rows after an audit was missing."""
    old, new = set(best), set(waiting)
    if new < old:
        return True
    return bool(old) and all(map(_is_placeholder, old)) and not any(map(_is_placeholder, new))


def _set_key(waiting: list[str]) -> str:
    return hashlib.sha256("\n".join(waiting).encode()).hexdigest()


def _stamp(now: datetime) -> str:
    return now.isoformat(timespec="seconds")


def migrate(goal: dict[str, Any]) -> dict[str, Any]:
    """Give a goal file of an older harness the budget keys, in place."""
    goal.setdefault("best", None)
    goal.setdefault("spent", {})
    goal.setdefault("reported", [])
    goal.setdefault("holds", 0)
    goal.setdefault("progress_at", goal.get("started_at"))
    goal.setdefault("parked_reason", None)
    goal.setdefault("parked_set", None)
    if goal.get("status") == "stuck":
        goal.update(status="parked", parked_reason="no-progress")
    goal.pop("stalls", None)
    goal.pop("fingerprint", None)
    return goal


def _budget_key(verdict: Verdict, waiting: list[str]) -> str:
    """A gate verdict spends its own budget, apart from the rows of the same set."""
    return _set_key([*waiting, f"kind:{verdict.kind}"] if verdict.kind in GATES else waiting)


def _refill(goal: dict[str, Any], best: list[str], now: datetime) -> None:
    goal.update(best=best, progress_at=_stamp(now), spent={}, reported=[])


def _note_progress(goal: dict[str, Any], verdict: Verdict, now: datetime) -> bool:
    """Record a smaller waiting set, and give every set a fresh budget. The first set is only a
    baseline: it moves no clock, so a goal file of an older harness ages from its start."""
    if verdict.kind in GATES:
        return False
    waiting = waiting_set(verdict)
    best = goal.get("best")
    if best is None:
        goal["best"] = waiting
        return False
    if not _is_progress(list(best), waiting):
        return False
    _refill(goal, waiting, now)
    return True


def _park(goal: dict[str, Any], reason: str, waiting: list[str]) -> None:
    goal.update(status="parked", parked_reason=reason, parked_set=waiting)


def _idle(goal: dict[str, Any], now: datetime) -> bool:
    since = ws.parse_ts(goal.get("progress_at"))
    return since is not None and now - since > IDLE_AFTER


def wake(goal: dict[str, Any], verdict: Verdict, now: datetime) -> bool:
    """Whether a parked goal is active again. A met verdict finishes it instead."""
    if verdict.kind == "met":
        goal["status"] = "met"
        return False
    if verdict.kind in GATES:
        return False
    waiting = waiting_set(verdict)
    best = goal.get("best")
    if best is None:
        goal["best"] = waiting
        return False
    parked = goal.get("parked_set")
    smaller = _is_progress(list(best), waiting)
    if not (smaller or (parked is not None and _is_progress(list(parked), waiting))):
        return False
    _refill(goal, waiting if smaller else list(best), now)
    goal.update(status="active", parked_reason=None, parked_set=None)
    return True


def decide(
    goal: dict[str, Any], verdict: Verdict, worked: Callable[[], bool], now: datetime
) -> tuple[int, str | None]:
    """The exit code of an active goal's stop and the message to the model, updating `goal`.

    `worked` says whether the session made a tool call since the last hold. It is read only when
    the budget of the waiting set has holds left.
    """
    if not verdict.holds:
        if verdict.kind == "met":
            goal["status"] = "met"
        elif verdict.kind == "blocked-asked":
            _note_progress(goal, verdict, now)
            _park(goal, "waits-on-operator", waiting_set(verdict))
        return 0, None
    waiting = waiting_set(verdict)
    if not _note_progress(goal, verdict, now) and _idle(goal, now):
        _park(goal, "idle", waiting)
        return 0, None
    if int(goal["holds"]) >= HOLD_CAP:
        _park(goal, "hold-cap", waiting)
        return 0, None
    key = _budget_key(verdict, waiting)
    spent = int(goal["spent"].get(key, 0))
    if spent < SET_BUDGET and worked():
        goal["spent"][key] = spent + 1
        return _held(goal, hold_message(verdict))
    goal["spent"][key] = SET_BUDGET
    if key not in goal["reported"]:
        goal["reported"].append(key)
        return _held(goal, report_message(verdict, waiting))
    _park(goal, "no-progress", waiting)
    return 0, None


def _held(goal: dict[str, Any], message: str) -> tuple[int, str]:
    goal["holds"] = int(goal["holds"]) + 1
    return 2, message


@dataclass(frozen=True, slots=True)
class Transcript:
    """Where the session's transcript lives, read only when a verdict needs it."""

    session: str
    root: Path
    named: Path | None = None

    def records(self) -> list[dict[str, Any]]:
        return _records(self.session, self.root, self.named)

    def last_assistant_text(self) -> str:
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
        rows = ws.task_rows(self.records(), [], _spec_re(Path.cwd()))
        return sum(1 for row in rows if row.state == "running")

    def worked_since_hold(self) -> bool:
        """Whether the session called a tool after the last hold of this hook. A session with
        no hold yet has worked."""
        records = self.records()
        held = [index for index, record in enumerate(records) if _is_hold_feedback(record)]
        if not held:
            return True
        return any(_has_tool_use(record) for record in records[held[-1] + 1 :])


def _is_hold_feedback(record: dict[str, Any]) -> bool:
    if record.get("type") != "user" or not record.get("isMeta"):
        return False
    text = ws.text_of((record.get("message") or {}).get("content"))
    return text.startswith(FEEDBACK_LEAD) and FEEDBACK_MARK in text


def _has_tool_use(record: dict[str, Any]) -> bool:
    if record.get("type") != "assistant":
        return False
    content = (record.get("message") or {}).get("content")
    return isinstance(content, list) and any(
        isinstance(block, dict) and block.get("type") == "tool_use" for block in content
    )


@cache
def _spec_levels(spec: str, mtime_ns: int) -> dict[str, str]:
    """The Level cell of each Done means row. `mtime_ns` keys the cache to one version."""
    source, rows = requirement_rows(Path(spec))
    return {row["id"]: row["level"] for row in rows} if source == "done-means" else {}


def levels_of(goal: dict[str, Any], cwd: Path | None = None) -> dict[str, dict[str, str]]:
    """The row levels of each spec of the goal. A spec whose saved path is gone, such as one in a
    removed worktree, is found again by its stem."""
    levels: dict[str, dict[str, str]] = {}
    saved = list(goal.get("specs") or [])
    for index, stem in enumerate(goal["stems"]):
        path: Path | None = Path(saved[index]) if index < len(saved) else None
        if path is None or not path.is_file():
            path = store.resolve_spec(stem, cwd)
        if path is not None and path.is_file():
            levels[stem] = _spec_levels(str(path), path.stat().st_mtime_ns)
    return levels


@cache
def _records(session: str, root: Path, named: Path | None) -> list[dict[str, Any]]:
    paths = ws.find_transcripts(session, root)
    if not paths and named is not None and named.is_file():
        paths = [named]
    return list(ws.load_records(paths))


def judge(
    goal: dict[str, Any],
    cwd: Path,
    transcript: Transcript,
    last_message: object,
    *,
    count_running: bool = True,
) -> tuple[Verdict, str | None]:
    """Read the facts `evaluate` needs, each only when the verdict can depend on it."""
    audits = {stem: store.load_audit(stem, cwd) for stem in goal["stems"]}
    reviews = (
        {stem: store.load_review(stem, cwd) for stem in goal["stems"]} if goal.get("codex") else {}
    )
    base = store.base_of(goal)
    head = store.branch_commit(base, cwd)
    in_origin = goal.get("level") != "pushed" or _in_origin(base, cwd)
    message = ""
    # An open row above the goal level waits on the operator as a blocked row does.
    if any(store.blocked_ids(saved) or store.open_ids(saved) for saved in audits.values() if saved):
        message = (
            last_message if isinstance(last_message, str) else transcript.last_assistant_text()
        )
    moved = frozenset(stem for stem, saved in audits.items() if saved and store.spec_moved(saved))
    levels = levels_of(goal, cwd)
    verdict = evaluate(goal, audits, head, in_origin, message, 0, reviews, moved, levels)
    if verdict.holds and count_running:
        running = transcript.running()
        verdict = evaluate(goal, audits, head, in_origin, message, running, reviews, moved, levels)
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


def report_message(verdict: Verdict, waiting: list[str]) -> str:
    lines = [f"goal-spec: the holds for this waiting set are spent ({verdict.kind})"]
    lines += [f"{stem}: {note}" for stem, note in verdict.notes.items()]
    lines.append(
        "End the turn with a plain report that names each waiting ID and what blocks it: "
        f"{', '.join(waiting) or 'none'}. The goal parks at the next stop and holds no turn "
        "until an audit shows fewer waiting rows."
    )
    return "\n".join(lines)


def stop(payload: dict[str, Any], fallback_session: str | None) -> int:
    session = payload.get("session_id") or fallback_session
    if not _is_session(session):
        return 0
    cwd = Path(payload["cwd"]) if isinstance(payload.get("cwd"), str) else Path.cwd()
    path = store.goal_path(str(session), cwd)
    goal = store.read_json(path)
    if goal is None or migrate(goal).get("status") not in LIVE:
        return 0
    try:
        return _stop_on_goal(goal, path, payload, cwd)
    # A crashed hook must not trap the session in a turn it cannot end. `status` shows the error.
    except (Exception, SystemExit) as error:  # noqa: BLE001 - recorded on the goal
        goal["last_error"] = f"{_now()} {type(error).__name__}: {error}"
        store.write_json(path, goal)
        print(
            f"goal-spec: the Stop hook failed and let the turn end: {goal['last_error']}",
            file=sys.stderr,
        )
        return 0


def _stop_on_goal(goal: dict[str, Any], path: Path, payload: dict[str, Any], cwd: Path) -> int:
    """Hold the turn, or let it end. `stop_hook_active` is no early return: a held stop sets it
    on the next turn, so the budget of the waiting set is the guard.

    A parked goal is judged without the running agents, because only a smaller waiting set wakes
    it, and it prints nothing while it stays parked.
    """
    named = payload.get("transcript_path")
    named_path = Path(named) if isinstance(named, str) and named else None
    root = named_path.parent.parent if named_path else PROJECTS_ROOT
    transcript = Transcript(goal["session"], root, named_path)
    message = payload.get("last_assistant_message")
    now = datetime.now(UTC)
    parked = goal["status"] == "parked"
    verdict, _ = judge(goal, cwd, transcript, message, count_running=not parked)
    _record_verdict(goal, verdict)
    if parked:
        if not wake(goal, verdict, now):
            store.write_json(path, goal)
            return 0
        if verdict.holds:
            verdict, _ = judge(goal, cwd, transcript, message)
            _record_verdict(goal, verdict)
    code, text = decide(goal, verdict, transcript.worked_since_hold, now)
    store.write_json(path, goal)
    if text:
        print(text, file=sys.stderr)
    return code


def _record_verdict(goal: dict[str, Any], verdict: Verdict) -> None:
    goal["last_verdict"] = {**verdict.as_json(), "at": _now()}
    goal["last_error"] = None


def _candidates(session: str, cwd: Path, root: Path) -> list[Path]:
    """The unsettled specs the session named, newest mention first, each once."""
    records = ws.load_records(ws.find_transcripts(session, root))
    mentions = ws.spec_mentions(records, _spec_re(cwd))
    found: list[Path] = []
    for named in sorted(mentions, key=lambda each: mentions[each][1], reverse=True):
        spec = store.resolve_spec(named, cwd)
        if spec is not None and spec not in found and store.status_of(spec) not in store.SETTLED:
            found.append(spec)
    return found


def _codex_missing() -> str | None:
    """Why Codex cannot review on this machine, or None. `login status` exits 1 with no login."""
    if shutil.which("codex") is None:
        return "the codex CLI is not on PATH. Install it with `npm install -g @openai/codex`."
    try:
        done = subprocess.run(
            ["codex", "login", "status"], capture_output=True, text=True, check=False, timeout=20
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        return f"`codex login status` failed: {error}"
    return None if done.returncode == 0 else "codex is not logged in. Run `codex login`."


def start(args: argparse.Namespace, cwd: Path) -> int:
    session = _checked_session(args.session)
    configured = store.default_base(cwd)
    args.base = args.base or configured
    base_commit = store.branch_commit(args.base, cwd)
    if base_commit is None:
        print(f"goal-spec: the branch {args.base!r} does not resolve", file=sys.stderr)
        return 1
    if args.codex and (missing := _codex_missing()):
        print(f"goal-spec: --codex refused, {missing}", file=sys.stderr)
        return 1
    specs: list[Path] = []
    for arg in args.specs:
        spec = store.resolve_spec(arg, cwd)
        if spec is None:
            print(f"goal-spec: no spec matches {arg!r}", file=sys.stderr)
            return 1
        specs.append(spec)
    if not specs:
        specs = _candidates(session, cwd, args.projects_root)
        if not specs:
            print(
                "goal-spec: this session named no unsettled spec. Pass a spec path.",
                file=sys.stderr,
            )
            return 1
        if len(specs) > 1:
            for number, spec in enumerate(specs, 1):
                print(f"{number}. {spec}")
            print(
                "goal-spec: several unsettled specs. Ask the operator which to build.",
                file=sys.stderr,
            )
            return EXIT_CHOOSE
    stems = [store.stem_of(spec) for spec in specs]
    started = _now()
    goal = {
        "session": session,
        "specs": [str(spec) for spec in specs],
        "stems": stems,
        "level": args.level,
        "codex": args.codex,
        "base": args.base,
        "base_commit": base_commit,
        "started_at": started,
        "status": "active",
        "best": None,
        "spent": {},
        "reported": [],
        "holds": 0,
        "progress_at": started,
        "parked_reason": None,
        "parked_set": None,
        "last_verdict": None,
        "last_error": None,
    }
    store.write_json(store.goal_path(session, cwd), goal)
    also = f" and Codex approves {args.base}" if args.codex else ""
    on = "" if args.base == configured else f" on {args.base}"
    print(
        f"goal-spec active for {', '.join(stems)}{on} at level {args.level}. "
        f"The turn ends when the saved audit shows zero open rows{also}."
    )
    return 0


def _goal_or_exit(args: argparse.Namespace, cwd: Path) -> tuple[dict[str, Any], Path]:
    session = _checked_session(args.session)
    path = store.goal_path(session, cwd)
    goal = store.read_json(path)
    if goal is None:
        raise SystemExit(f"goal-spec: no goal for session {session}")
    return migrate(goal), path


def _fresh(goal: dict[str, Any], args: argparse.Namespace, cwd: Path) -> Verdict:
    transcript = Transcript(goal["session"], args.projects_root)
    return judge(goal, cwd, transcript, None)[0]


def status(args: argparse.Namespace, cwd: Path) -> int:
    goal, _ = _goal_or_exit(args, cwd)
    last = goal.get("last_verdict") or {}
    verdict = _fresh(goal, args, cwd)
    print(
        f"goal-spec {goal.get('status')} for {', '.join(goal['stems'])} on {store.base_of(goal)} "
        f"at level {goal.get('level')}, started {goal.get('started_at')}"
    )
    spent = int(goal["spent"].get(_budget_key(verdict, waiting_set(verdict)), 0))
    print(f"parked: {goal.get('parked_reason') or 'none'}")
    print(f"holds on this waiting set: {spent} of {SET_BUDGET}")
    print(f"holds in total: {goal['holds']} of {HOLD_CAP}")
    print(f"last progress: {goal.get('progress_at') or 'never'}")
    print(f"last verdict: {last.get('kind', 'none')} at {last.get('at', 'never')}")
    print(f"last error: {goal.get('last_error') or 'none'}")
    print(f"now: {verdict.kind}")
    for stem, note in verdict.notes.items():
        print(f"{stem}: {note}")
    if goal.get("codex"):
        for stem in goal["stems"]:
            print(f"codex review of {stem}: {_review_line(store.load_review(stem, cwd))}")
    print(verdict.reason)
    return 0


def _review_line(review: dict[str, Any] | None) -> str:
    if review is None:
        return "none"
    blocking = ", ".join(store.open_blocking_ids(review)) or "none"
    return (
        f"{review.get('verdict')} at {store.base_of(review)} {_short(store.head_of(review))}, "
        f"pass {review.get('pass')}, open blocking {blocking}"
    )


def clear(args: argparse.Namespace, cwd: Path) -> int:
    goal, path = _goal_or_exit(args, cwd)
    goal["status"] = "cleared"
    store.write_json(path, goal)
    print(f"goal-spec cleared for {', '.join(goal['stems'])}.")
    return 0


def check(args: argparse.Namespace, cwd: Path) -> int:
    goal, _ = _goal_or_exit(args, cwd)
    print(json.dumps(_fresh(goal, args, cwd).as_json(), indent=2))
    return 0


def _parser(command: str) -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog=f"ah spec goal {command}")
    parser.add_argument(
        "--session",
        default=os.environ.get("CLAUDE_CODE_SESSION_ID") or os.environ.get("CODEX_THREAD_ID"),
    )
    parser.add_argument(
        "--projects-root", type=Path, default=PROJECTS_ROOT, help="where transcripts live"
    )
    if command == "start":
        parser.add_argument(
            "--base", help="the branch the goal is judged on; default harness.baseBranch"
        )
        parser.add_argument("--level", choices=LEVELS, default="merged")
        parser.add_argument(
            "--codex", action="store_true", help="Codex must also approve the base branch"
        )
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
        print(f"usage: ah spec goal {{{','.join(COMMANDS)}}} [...]", file=sys.stderr)
        return 2
    # Intermixed, so `start spec-a --level pushed spec-b` reads both specs.
    args = _parser(command).parse_intermixed_args(argv[1:])
    return COMMANDS[command](args, Path.cwd())
