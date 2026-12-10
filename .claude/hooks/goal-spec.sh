#!/usr/bin/env bash
PY="${CLAUDE_PROJECT_DIR:-.}/.claude/hooks/goal-spec.py"  # python3 guard; $1 is Stop, start, status, clear or check
[ -f "$PY" ] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0
# goal-spec.py imports the spec-audit skill's audit_file.py. Without it, every Stop printed an
# import error and let the turn end. No goal can exist without that file, so Stop is silent.
# start, status, clear and check still run, and name the missing file.
AUDIT="${CLAUDE_PROJECT_DIR:-.}/.claude/skills/spec-audit/audit_file.py"
[ "${1:-}" = Stop ] && [ ! -f "$AUDIT" ] && exit 0
exec python3 "$PY" "$@"
