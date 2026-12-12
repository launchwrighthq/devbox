#!/usr/bin/env python3
"""Holds a turn once when its reply names a row ID with no words (the `operator-report` rule).

    reply-row-ids.py Stop    the payload arrives on stdin

`agent_harness.reply` reads the reply and finds the IDs. The test is one of shape, so a token
that is no row ID can be a finding: a second Stop that flags the same tokens lets the turn end.
"""

from __future__ import annotations

import os
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))

from agent_harness import hookio, reply  # noqa: E402

HOOK = "reply-row-ids"
RULE = (
    "A row ID never stands alone in a message to the user. Say in a few words what the row is, "
    'then give the ID in parentheses: "Needs the app on the new version (R4) first". A table '
    'cell never says "same" or "see above".'
)


def stop(payload: dict[str, Any]) -> int:
    """Exit 2 with the findings of the reply, once per set of flagged tokens."""
    cwd = payload.get("cwd")
    folder = Path(cwd if isinstance(cwd, str) and cwd else os.getcwd())
    text = reply.last_reply(payload)
    found = reply.findings(text)
    try:
        state = hookio.stop_state(HOOK, payload, folder)
        if not hookio.holds_once(state, found, reply.flagged(text)):
            return 0
    except (OSError, UnicodeError) as error:
        # Without a saved mark the hold could repeat, so the turn ends.
        print(f"{HOOK}: {error}; no verdict", file=sys.stderr)
        return 0
    held = [*(f"{HOOK}: {f}" for f in found), RULE]
    last = "Send the reply again with the words. A token that is no row ID needs no change."
    print("\n".join([*held, last]), file=sys.stderr)
    return 2


def main() -> None:
    payload = hookio.read_payload(HOOK)
    if payload is not None and sys.argv[1:2] == ["Stop"]:
        sys.exit(stop(payload))


if __name__ == "__main__":
    main()
