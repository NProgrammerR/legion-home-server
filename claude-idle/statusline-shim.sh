#!/bin/bash
# Claude Code statusLine shim: caches the payload's rate_limits (Pro/Max) to
# ~/.cache/claude-usage.json for idle-runner.sh, and prints a short status line.
# Same idea as imbue-ai/mngr libs/mngr_claude_usage. No credentials involved.
exec python3 -I -c '
import json, sys, time, os
try:
    d = json.load(sys.stdin)
except Exception:
    print(""); sys.exit(0)
rl = d.get("rate_limits") or {}
out = os.path.expanduser("~/.cache/claude-usage.json")
if rl:
    tmp = out + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"captured_at": int(time.time()), "rate_limits": rl}, f)
    os.replace(tmp, out)
def pct(k):
    v = (rl.get(k) or {}).get("used_percentage")
    return "?" if v is None else f"{v:.0f}%"
model = (d.get("model") or {}).get("display_name", "")
print(model + "  5h:" + pct("five_hour") + " 7d:" + pct("seven_day"))
'
