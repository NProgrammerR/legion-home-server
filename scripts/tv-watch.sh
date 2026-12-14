#!/bin/bash
# Stop TV streaming on legion when the TV is off/standby:
# kills Moonlight (tvmon stream) and sends the kiosk Chrome back to its home page.
# Polls the TV's REST API; "off" = PowerState != on, or unreachable, for 2 checks in a row (~6s).
# While the TV stays off, the Moonlight/kiosk check runs once on the on->off transition and then only every
# RECHECK polls (~60s), so idle hours don't spawn curl+python every 3s.
TV=192.168.1.X; INTERVAL=3; NEED=2; RECHECK=${RECHECK:-20}
log() { echo "$(date '+%F %T') $*"; }
off=0
while :; do
  st=$(curl -s -m4 "http://$TV:8001/api/v2/" | grep -o '"PowerState":"[a-z]*"' | cut -d'"' -f4)
  if [ "$st" = on ]; then off=0; else off=$((off+1)); fi
  if [ "$off" -ge "$NEED" ] && [ $(( (off - NEED) % RECHECK )) -eq 0 ]; then
    if pgrep -f 'Moonlight.AppImage stream' >/dev/null; then
      pkill -f 'Moonlight.AppImage stream' && log "TV ${st:-unreachable}: stopped Moonlight"
    fi
    url=$(curl -s -m3 127.0.0.1:9222/json | python3 -c 'import json,sys; print(next((t["url"] for t in json.load(sys.stdin) if t["type"]=="page"),""))' 2>/dev/null)
    if [ -n "$url" ] && [[ "$url" != file://*home.html ]]; then
      "$HOME/.local/bin/media" open home >/dev/null 2>&1 && log "TV ${st:-unreachable}: kiosk $url -> home"
    fi
  fi
  sleep $INTERVAL
done
