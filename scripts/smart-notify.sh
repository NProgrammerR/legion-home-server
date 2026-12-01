#!/bin/sh
# smartd warning -> phone notification through Home Assistant (no mail transport on this host).
# Hook (root): /etc/smartd.conf line `-M exec /home/legion/scripts/smart-notify.sh`.
# smartd sets SMARTD_DEVICE, SMARTD_FAILTYPE, SMARTD_MESSAGE. Test: SMARTD_MESSAGE=test sh smart-notify.sh
T=$(cat /home/legion/.ha_token)
MSG=$(printf '%s: %s' "${SMARTD_FAILTYPE:-test}" "${SMARTD_MESSAGE:-no message}" | tail -c 400 | tr '"\\\n' "'/ ")
curl -sf -m 20 -X POST \
  -H "Authorization: Bearer $T" -H "Content-Type: application/json" \
  -d "{\"title\":\"legion: disk warning ${SMARTD_DEVICE:-}\",\"message\":\"$MSG\"}" \
  http://localhost:8123/api/services/notify/mobile_app_phone >/dev/null
