#!/bin/bash
# Run a Claude job when there is spare quota (like imbue-ai/mngr cron_recipes
# spare-capacity.sh + dispatch-task.sh). Usage data comes from
# ~/.cache/claude-usage.json, written by statusline-shim.sh.
#   idle-runner.sh           check, and run ~/claude-idle/job.sh if spare
#   idle-runner.sh --check   only print the decision (exit 0 = spare)
# Spare = 5h used < MAX_5H% AND weekly used < elw*(1 - TAPER*(100-elw)/100)
# (elw = % of the 7-day cycle elapsed: starts 30% under pace, meets it at the end).
set -euo pipefail
DIR="$HOME/claude-idle"
CACHE="$HOME/.cache/claude-usage.json"
JOB="$DIR/job.sh"
MAX_5H="${MAX_5H:-80}"
TAPER="${TAPER:-0.30}"
MAX_AGE_MIN="${MAX_AGE_MIN:-60}"     # don't trust older data unless the window has reset
JOB_TIMEOUT="${JOB_TIMEOUT:-2h}"
log() { echo "$(date '+%F %T') $*" | tee -a "$DIR/logs/idle-runner.log"; }

refresh() {  # tiny interactive Haiku session so the statusline shim rewrites the cache
  (cd "$HOME/claude-rc" && timeout 90 script -qc "$HOME/.local/bin/claude --model haiku 'reply ok'" /dev/null >/dev/null 2>&1) || true
}
decide() { python3 -I - "$CACHE" "$MAX_5H" "$TAPER" "$MAX_AGE_MIN" <<'PY'
import json, sys, time
cache, max5, taper, max_age = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]), float(sys.argv[4])
try:
    d = json.load(open(cache))
except Exception:
    print("NO no usage data yet (open an interactive Claude session once)"); sys.exit()
now = time.time(); age = (now - d["captured_at"]) / 60
rl = d.get("rate_limits") or {}
def window(key, length):
    w = rl.get(key) or {}
    used, reset = w.get("used_percentage"), w.get("resets_at")
    if reset is not None and now >= reset:
        return 0.0, 100.0 * 0 / length, True           # window rolled over since capture
    if used is None or reset is None:
        return None, None, False
    return float(used), 100.0 * (length - (reset - now)) / length, False
u5, _, r5 = window("five_hour", 5 * 3600)
uw, elw, rw = window("seven_day", 7 * 86400)
if u5 is None or uw is None:
    print("NO rate_limits missing in cache"); sys.exit()
if age > max_age and not (r5 and rw):
    print(f"NO data is {age:.0f} min old (5h {u5:.0f}%, 7d {uw:.0f}%)"); sys.exit()
line = elw * (1 - taper * (100 - elw) / 100)
info = f"5h {u5:.0f}% (<{max5:.0f}), 7d {uw:.1f}% (<{line:.1f}, {elw:.0f}% of week elapsed), data {age:.0f} min old"
print(("YES " if u5 < max5 and uw < line else "NO ") + info)
PY
}
decision=$(decide)
if [[ $decision == "NO data is"* || $decision == "NO no usage"* ]]; then refresh; decision=$(decide); fi

if [[ "${1:-}" == "--check" ]]; then echo "$decision"; [[ $decision == YES* ]]; exit; fi
[[ $decision == YES* ]] || { log "skip: ${decision#NO }"; exit 0; }
[[ -x "$JOB" ]] || { log "spare (${decision#YES }) but no executable $JOB"; exit 0; }

exec 9>"$DIR/.lock"
flock -n 9 || { log "skip: previous job still running"; exit 0; }
log "run: ${decision#YES }"
rc=0; timeout "$JOB_TIMEOUT" "$JOB" >>"$DIR/logs/job-$(date +%F).log" 2>&1 || rc=$?
log "job finished rc=$rc"
