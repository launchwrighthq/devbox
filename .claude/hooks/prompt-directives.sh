#!/usr/bin/env bash
# python3 guard for the UserPromptSubmit directive-expander (see prompt-directives.py).
# Passes stdin (the hook payload) straight through to python.
PY="${CLAUDE_PROJECT_DIR:-.}/.claude/hooks/prompt-directives.py"
[ -f "$PY" ] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0
exec python3 "$PY"
