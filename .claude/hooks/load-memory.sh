#!/usr/bin/env bash
# The flag check spares Python startup on every tool call. It is keyed on the SESSION id, never a
# PID: each hook runs in a fresh shell, so a PID-keyed flag re-injected the index after every call.
SID="${CLAUDE_CODE_SESSION_ID:-}"
FLAG="${TMPDIR:-/tmp}/claude-memory-loaded-${SID:-nosession-$$}"
[ -f "$FLAG" ] && exit 0
PY="${CLAUDE_PROJECT_DIR:-.}/.claude/hooks/inject-memory.py"
[ -f "$PY" ] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0
exec python3 "$PY" "${1:-PreToolUse}"
