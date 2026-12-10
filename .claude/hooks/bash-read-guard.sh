#!/usr/bin/env bash
# python3 guard for the PreToolUse Bash read decider (see bash-read-guard.py).
# Passes stdin (the hook payload) straight through to python.
PY="${CLAUDE_PROJECT_DIR:-.}/.claude/hooks/bash-read-guard.py"
[ -f "$PY" ] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0
exec python3 "$PY"
