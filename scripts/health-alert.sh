#!/bin/bash
# health-alert.sh: push a phone alert (via Home Assistant) when something on legion breaks, and when it recovers.
# Run every 5 min by ~/.config/systemd/user/health-alert.timer.
# Checks: containers with a restart policy not running/unhealthy, HA and Immich HTTP, failed systemd units
# (system + user), disk use >= DISK_MAX %, last successful backup older than BACKUP_MAX_H hours.
# Notifies only on change (new problem / problem cleared). If HA itself is down the message can't be sent;
# it stays pending and is sent once HA answers again.
# Test without touching anything: HEALTH_ALERT_FAKE="fake problem" ~/scripts/health-alert.sh
# Send test to HA sidebar instead of phone: NOTIFY_SVC=persistent_notification
# Dry run (print, no push, no state change): ~/scripts/health-alert.sh --dry-run
set -u
DISK_MAX=85
BACKUP_MAX_H=36
STATE_DIR=$HOME/.local/state/health-alert
mkdir -p "$STATE_DIR"
PREV=$STATE_DIR/problems
PENDING=$STATE_DIR/pending
DRY=0; [ "${1:-}" = --dry-run ] && DRY=1

problems=()

# Containers: every container with a restart policy is expected to be running (and healthy if it has a healthcheck)
while read -r name policy status health; do
  case $policy in always|unless-stopped|on-failure) ;; *) continue ;; esac
  if [ "$status" != running ]; then problems+=("container $name is $status")
  elif [ "$health" = unhealthy ]; then problems+=("container $name is unhealthy"); fi
done < <(docker inspect -f '{{.Name}} {{.HostConfig.RestartPolicy.Name}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' $(docker ps -aq) 2>/dev/null | sed 's#^/##')

# HTTP endpoints (any HTTP answer counts as up; 000 = no answer)
http() { curl -s -o /dev/null -m 10 -w '%{http_code}' "$1"; }
[ "$(http http://localhost:8123/manifest.json)" = 000 ] && problems+=("Home Assistant :8123 not answering")
[ "$(http http://localhost:2283/api/server/ping)" = 000 ] && problems+=("Immich :2283 not answering")

# Failed systemd units
for u in $(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}'); do problems+=("system unit $u failed"); done
for u in $(systemctl --user --failed --no-legend --plain 2>/dev/null | awk '{print $1}'); do problems+=("user unit $u failed"); done

# Disk use
while read -r pct mnt; do
  pct=${pct%\%}
  [ "$pct" -ge "$DISK_MAX" ] && problems+=("disk $mnt at ${pct}%")
done < <(df --output=pcent,target / /mnt/backup 2>/dev/null | tail -n +2)

# Backup age (backup-failure-notify already covers failed runs; this catches runs that never happened)
last=$(systemctl --user show backup.service -p ExecMainExitTimestamp --value)
res=$(systemctl --user show backup.service -p Result --value)
if [ -n "$last" ]; then
  age_h=$(( ( $(date +%s) - $(date -d "$last" +%s) ) / 3600 ))
  [ "$age_h" -ge "$BACKUP_MAX_H" ] && problems+=("last backup run ${age_h}h ago")
  [ "$res" != success ] && problems+=("last backup result: $res")
else
  # no run since boot: fall back to the journal
  lastj=$(journalctl --user -u backup.service -o short-unix --no-pager 2>/dev/null | grep 'Finished backup.service' | tail -1 | cut -d. -f1)
  if [ -z "$lastj" ] || [ $(( ( $(date +%s) - lastj ) / 3600 )) -ge "$BACKUP_MAX_H" ]; then problems+=("no backup in ${BACKUP_MAX_H}h"); fi
fi

[ -n "${HEALTH_ALERT_FAKE:-}" ] && problems+=("$HEALTH_ALERT_FAKE")

now=$(printf '%s\n' "${problems[@]}" | sed '/^$/d' | sort)
old=$(cat "$PREV" 2>/dev/null)
new_p=$(comm -13 <(echo "$old" | sed '/^$/d') <(echo "$now" | sed '/^$/d'))
gone_p=$(comm -23 <(echo "$old" | sed '/^$/d') <(echo "$now" | sed '/^$/d'))

msg=""
[ -n "$new_p" ] && msg+="PROBLEM: $(echo "$new_p" | paste -sd ';' | sed 's/;/; /g'). "
[ -n "$gone_p" ] && msg+="OK again: $(echo "$gone_p" | paste -sd ';' | sed 's/;/; /g'). "

if [ $DRY = 1 ]; then
  echo "current: ${now:-none}"; echo "would send: ${msg:-nothing}"; exit 0
fi

[ -n "$msg" ] && echo "$(date '+%d.%m %H:%M') $msg" >> "$PENDING"
echo "$now" > "$PREV"

# Try to deliver everything pending
if [ -s "$PENDING" ]; then
  body=$(tail -c 900 "$PENDING" | tr '"\\\n' "'/ ")
  T=$(cat "$HOME/.ha_token")
  if curl -sf -m 15 -X POST -H "Authorization: Bearer $T" -H "Content-Type: application/json" \
       -d "{\"title\":\"legion health\",\"message\":\"$body\"}" \
       http://localhost:8123/api/services/notify/${NOTIFY_SVC:-mobile_app_phone} >/dev/null; then
    echo "sent: $body"; : > "$PENDING"
  else
    echo "notify failed, kept pending: $body"
  fi
fi
exit 0
