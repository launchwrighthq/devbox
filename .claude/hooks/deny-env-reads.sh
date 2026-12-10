#!/usr/bin/env bash
# Refuses `.env.production` and `*.secret` (replaces Read deny rules that broke on relative paths).
# Any command naming a guarded file is refused, even in prose, so source/< file/python -c are blocked.
set -uo pipefail
shopt -s nocasematch

payload=$(cat)

# A guarded name, bounded so that `.env.production.example`, `provider.secret.env` and
# `myapp.env.production` are not it.
guarded='(\.env\.production|[A-Za-z0-9_-]+\.secret)'
edge='[^A-Za-z0-9._-]'

deny() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s holds live production credentials, and this hook refuses any command naming it. Read the matching .example for key names, and keep the name out of shell text such as a commit message."}}\n' "$1"
  exit 0
}

# Guard must not wave calls through when jq is absent. Fallback refuses the name everywhere.
if ! command -v jq >/dev/null 2>&1; then
  [[ $payload =~ (^|$edge)$guarded($edge|$) ]] && deny "That file"
  exit 0
fi

tool=$(printf '%s' "$payload" | jq -r '.tool_name // ""')

case "$tool" in
Read | Edit | Write | NotebookEdit)
  path=$(printf '%s' "$payload" | jq -r '.tool_input.file_path // .tool_input.path // ""')
  [[ $path =~ (^|/)$guarded$ ]] && deny "${path##*/}"
  ;;
Grep | Glob)
  # Check glob/pattern too; path is a DIRECTORY for both, and pattern rides on glob/pattern.
  names=$(printf '%s' "$payload" | jq -r '[.tool_input.file_path // "", .tool_input.path // "",
    .tool_input.glob // "",
    (if .tool_name == "Glob" then .tool_input.pattern // "" else "" end)] | join(" ")')
  [[ $names =~ (^|$edge)$guarded($edge|$) ]] && deny "That file"
  ;;
Bash)
  cmd=$(printf '%s' "$payload" | jq -r '.tool_input.command // ""')
  [[ $cmd =~ (^|$edge)$guarded($edge|$) ]] && deny "That file"
  ;;
esac

exit 0
