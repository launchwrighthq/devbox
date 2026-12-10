#!/usr/bin/env python3
"""Inject the project memory index into the model's context, once per session.

The flag file is keyed on the SESSION, never a pid: each hook runs in a fresh shell, so a PPID
key never matched its own earlier write and re-injected the index after every tool result
(thousands of flag files in /tmp, hundreds of them within minutes). The id arrives as `CLAUDE_CODE_SESSION_ID` and
as `session_id` on stdin; read the env first, because load-memory.sh sees only that one. A
session identifying itself neither way falls back to a per-process key, which injects too often.
"""

import json
import os
import sys
from pathlib import Path

MAX_LINES = 200  # bound the startup token cost


def session_key(payload: str) -> str:
    """The stable per-session flag key. Env first, then stdin, then a PID fallback."""
    env = os.environ.get("CLAUDE_CODE_SESSION_ID")
    if env:
        return env
    try:
        sid = json.loads(payload).get("session_id")
    except (ValueError, AttributeError):
        sid = None
    return sid or f"nosession-{os.getppid()}"


def main() -> None:
    event = sys.argv[1] if len(sys.argv) > 1 else "PreToolUse"
    payload = sys.stdin.read() if not sys.stdin.isatty() else ""
    tmp = os.environ.get("TMPDIR", "/tmp")
    flag = Path(tmp) / f"claude-memory-loaded-{session_key(payload)}"
    if flag.exists():
        return
    project = Path(os.environ.get("CLAUDE_PROJECT_DIR", os.getcwd()))
    index = project / ".claude" / "memory" / "memory.md"
    if not index.exists():
        return
    flag.touch()
    lines = index.read_text(encoding="utf-8").splitlines()[:MAX_LINES]
    context = (
        f"=== Project memory index ({index}) ===\n"
        "Load a topic file from .claude/memory/ only when the task needs it.\n\n" + "\n".join(lines)
    )
    print(
        json.dumps(
            {
                "hookSpecificOutput": {
                    "hookEventName": event,
                    "additionalContext": context,
                }
            }
        )
    )


if __name__ == "__main__":
    try:
        main()
    except Exception:  # noqa: BLE001 - never break a session over a context hook
        sys.exit(0)
