#!/usr/bin/env bash
# A legacy hook path of [harness.legacyHooks] in .agents/harness.toml. ah install writes this shim: it runs the hook bash-read-guard.
set -u
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
payload=$(cat; printf x)
payload=${payload%x}
read_event='import json, sys; print(json.load(sys.stdin)["hook_event_name"])'
event=$(printf '%s' "$payload" | python3 -c "$read_event" 2>/dev/null) || {
  echo ".claude/hooks/bash-read-guard.sh: the payload holds no hook_event_name, so the hook bash-read-guard did not run" >&2
  exit 1
}
printf '%s' "$payload" | python3 "$root/.claude/agent-harness/hooks/bash-read-guard.py" "$event"
