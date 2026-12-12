#!/usr/bin/env python3
# A legacy hook path of [harness.legacyHooks] in .agents/harness.toml. ah install writes this shim: it runs the hook workspace-guard.
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).absolute().parents[2]
payload = sys.stdin.buffer.read()
try:
    event = str(json.loads(payload)["hook_event_name"])
except (ValueError, TypeError, KeyError) as error:
    sys.exit(f".claude/hooks/workspace-guard.py: the payload holds no hook_event_name ({error!r}), so the hook workspace-guard did not run")
done = subprocess.run(["python3", str(ROOT / ".claude/agent-harness/hooks/workspace-guard.py"), event], input=payload, check=False)
sys.exit(done.returncode)
