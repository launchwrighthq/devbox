#!/usr/bin/env python3
"""UserPromptSubmit hook: add directives to the model's context for flags and goals in a prompt.

The output is `hookSpecificOutput.additionalContext`; this event's schema has no `prompt` field,
so a rewritten prompt would land in a field the harness never reads. The flags are whole words
anywhere in the prompt: `-u` for maximum reasoning depth, `-e` to weigh evidence briefly, `-d` to
think hard and keep it simple. The harness runs a slash command only when the prompt BEGINS with
one, so a `/goal-spec` typed further in asks for the skill here: many prompts carried a dead `/goal`.
"""

from __future__ import annotations

import json
import re
import sys

DIRECTIVES = {
    "-u": "Use the maximum amount of reasoning on this. Be thorough.",
    "-e": "Analyze carefully: weigh the evidence, do NOT jump to conclusions, then answer in short.",
    "-d": "Think hard. Keep it simple. Answer in short.",
}

# A slash or a word character before the slash means a path such as `skills/goal-spec/`.
GOAL_SPEC_RE = re.compile(r"(?<![\w/])/goal-spec(?![\w/-])")
# Not followed by `-`, so `/goal-spec` never also reads as the built-in.
GOAL_RE = re.compile(r"(?<![\w/])/goal(?![\w/-])")

GOAL_WARNING = (
    "The operator typed /goal inside a longer message, so no built-in goal is active. "
    "Say so in your first line, and offer /goal-spec for spec work."
)


def _embedded(pattern: re.Pattern[str], prompt: str) -> list[re.Match[str]]:
    """The matches past the prompt's start, or none when the prompt begins with the command: the
    harness has already run that one, and a second note would run it twice."""
    lead = len(prompt) - len(prompt.lstrip())
    found = list(pattern.finditer(prompt))
    if any(match.start() == lead for match in found):
        return []
    return found


def goal_notes(prompt: str) -> list[str]:
    notes = []
    spec = _embedded(GOAL_SPEC_RE, prompt)
    if spec:
        args = prompt[spec[0].end() :].split("\n", 1)[0].strip()
        tail = f"with these arguments: {args}" if args else "with no arguments."
        notes.append(
            f"The operator asked for /goal-spec inside the message. Run the goal-spec skill now {tail}"
        )
    if _embedded(GOAL_RE, prompt):
        notes.append(GOAL_WARNING)
    return notes


def main() -> None:
    data = json.load(sys.stdin)
    prompt = data.get("prompt", "")
    if not isinstance(prompt, str) or not prompt.strip():
        return
    flags = [
        directive
        for flag, directive in DIRECTIVES.items()
        if re.search(rf"(?:^|\s){re.escape(flag)}(?:\s|$)", prompt)
    ]
    notes = flags + goal_notes(prompt)
    if not notes:
        return
    context = "\n\n".join(notes)
    print(
        json.dumps(
            {"hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": context}}
        )
    )


if __name__ == "__main__":
    try:
        main()
    except Exception:  # noqa: BLE001 - a malformed payload must not block the prompt
        sys.exit(0)
