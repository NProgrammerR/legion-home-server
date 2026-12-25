#!/bin/bash
# health-alert.sh: push a phone alert (via Home Assistant) when something on legion breaks, and when it recovers.
# Run every 5 min by ~/.config/systemd/user/health-alert.timer.
# Checks: containers with a restart policy not running/unhealthy, EXPECTED containers missing entirely, HA and Immich HTTP, failed systemd units
# (system + user), disk use >= DISK_MAX % and >= DISK_CRIT %, / losing >= DISK_GROWTH_GB_H GB free in ~1 h, last successful backup older than BACKUP_MAX_H hours,
# /mnt/backup not mounted, USER_UNITS not active, HA integrations in setup_error/setup_retry,
# CPU/NVMe/GPU temperature over limit, clock not NTP-synced. (SMART warnings: smartd -> smart-notify.sh.)
# Notifies only on change (new problem / problem cleared). If HA itself is down the message can't be sent;
# it stays pending and is sent once HA answers again.
# Test without touching anything: HEALTH_ALERT_FAKE="fake problem" ~/scripts/health-alert.sh
# Send test to HA sidebar instead of phone: NOTIFY_SVC=persistent_notification
# Dry run (print, no push, no state change): ~/scripts/health-alert.sh --dry-run
set -u
DISK_MAX=85
DISK_CRIT=${DISK_CRIT:-95}                  # second, separate alert
DISK_GROWTH_GB_H=${DISK_GROWTH_GB_H:-5}     # alert if / loses this much free space within ~1 h
BACKUP_MAX_H=36
USER_UNITS=${USER_UNITS:-"power-watch whisper-gpu backup.timer"}   # drop whisper-gpu here if voice is retired
# Containers that must exist (same list as post-reboot-check.sh / update-all.sh); catches a removed container,
# which the restart-policy check below can't see. Set EXPECTED="" to disable.
EXPECTED=${EXPECTED-"homeassistant matter-server openwakeword immich_server immich_machine_learning immich_postgres immich_redis homepage dockerproxy syncthing qbittorrent"}
TEMP_CPU_MAX=${TEMP_CPU_MAX:-90}
TEMP_CPU_HOLD=${TEMP_CPU_HOLD:-30}          # CPU must stay hot this many seconds (short load spikes are normal)
# NVMe: per drive, NVME_MARGIN degrees below the drive's own warning threshold (hwmon temp1_max; Samsung 68 -> 64,
# WD 83 -> 79). Falls back to 70 if the drive reports none. Set TEMP_NVME_MAX to force one limit for all drives.
TEMP_NVME_MAX=${TEMP_NVME_MAX:-}
NVME_MARGIN=${NVME_MARGIN:-4}
TEMP_GPU_MAX=${TEMP_GPU_MAX:-85}
STATE_DIR=$HOME/.local/state/health-alert
mkdir -p "$STATE_DIR"
PREV=$STATE_DIR/problems
PENDING=$STATE_DIR/pending
DRY=0; [ "${1:-}" = --dry-run ] && DRY=1

problems=()

# Containers: every container with a restart policy is expected to be running (and healthy if it has a healthcheck)
# (if the docker daemon itself doesn't answer, that is reported instead of silently checking nothing)
# (timeout: a frozen daemon must not hang this script, or the timer never fires again)
if ids=$(timeout -k 5 20 docker ps -aq 2>/dev/null); then
  [ -n "$ids" ] && while read -r name policy status health; do
    case $policy in always|unless-stopped|on-failure) ;; *) continue ;; esac
    if [ "$status" != running ]; then problems+=("container $name is $status")
    elif [ "$health" = unhealthy ]; then problems+=("container $name is unhealthy"); fi
  done < <(timeout -k 5 20 docker inspect -f '{{.Name}} {{.HostConfig.RestartPolicy.Name}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' $ids 2>/dev/null | sed 's#^/##')
  if [ -n "$EXPECTED" ] && names=$(timeout -k 5 20 docker ps -a --format '{{.Names}}' 2>/dev/null); then
    for c in $EXPECTED; do
      grep -qxF "$c" <<<"$names" || problems+=("container $c missing")
    done
  fi
else
  problems+=("docker daemon not answering")
fi

# HTTP endpoints (any HTTP answer counts as up; 000 = no answer)
http() { curl -s -o /dev/null -m 10 -w '%{http_code}' "$1"; }
[ "$(http http://localhost:8123/manifest.json)" = 000 ] && problems+=("Home Assistant :8123 not answering")
[ "$(http http://localhost:2283/api/server/ping)" = 000 ] && problems+=("Immich :2283 not answering")

# Failed systemd units
for u in $(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}'); do problems+=("system unit $u failed"); done
for u in $(systemctl --user --failed --no-legend --plain 2>/dev/null | awk '{print $1}'); do problems+=("user unit $u failed"); done

# Disk use (message text must stay stable while the problem lasts, or it re-alerts on every change)
while read -r pct mnt; do
  pct=${pct%\%}
  [ "$pct" -ge "$DISK_MAX" ] && problems+=("disk $mnt at >=${DISK_MAX}%")
  [ "$pct" -ge "$DISK_CRIT" ] && problems+=("disk $mnt at >=${DISK_CRIT}% (critical)")
done < <(df --output=pcent,target / /mnt/backup 2>/dev/null | tail -n +2)

# Disk growth on / (catches runaway writers hours before DISK_MAX; 15.12.2026 a crash loop wrote ~7 GB/h).
# History of "epoch avail_kB" per run, kept 3 h; compares with the newest sample at least ~1 h old.
if [ $DRY = 0 ]; then
  H=$STATE_DIR/disk-root-hist; nowt=$(date +%s); avail=$(df --output=avail / | tail -1 | tr -d ' ')
  { [ -f "$H" ] && awk -v t="$nowt" '$1 >= t - 10800' "$H"; echo "$nowt $avail"; } > "$H.tmp" && mv "$H.tmp" "$H"
fi
if ref=$(awk -v t="$(date +%s)" '$1 <= t - 3300 {r=$2} END {if (r != "") print r; else exit 1}' "$STATE_DIR/disk-root-hist" 2>/dev/null); then
  drop_gb=$(( (ref - $(df --output=avail / | tail -1 | tr -d ' ')) / 1048576 ))
  [ "$drop_gb" -ge "$DISK_GROWTH_GB_H" ] && problems+=("disk / filling fast (>=${DISK_GROWTH_GB_H} GB in 1 h)")
fi

# Backup disk mounted? (fstab has nofail: if the NVMe is missing, restic would write into / instead)
mountpoint -q /mnt/backup || problems+=("backup disk /mnt/backup not mounted")

# Long-running user services that must be active (systemctl --failed misses cleanly stopped or restart-looping ones)
for u in $USER_UNITS; do
  st=$(systemctl --user is-active "$u" 2>/dev/null)
  [ "$st" = active ] || problems+=("user service $u is ${st:-unknown}")
done

# Home Assistant integrations that failed to set up (only if the API answers; HA down is reported above)
if T=$(cat "$HOME/.ha_token" 2>/dev/null) && entries=$(curl -sf -m 10 -H @<(printf 'Authorization: Bearer %s\n' "$T") http://localhost:8123/api/config/config_entries/entry); then
  while read -r line; do [ -n "$line" ] && problems+=("$line"); done < <(printf '%s' "$entries" | python3 -c '
import json, sys
for e in json.load(sys.stdin):
    if not e.get("disabled_by") and e.get("state") in ("setup_error", "setup_retry", "migration_error", "failed_unload"):
        print("HA integration %s (%s) %s" % (e.get("domain"), e.get("title"), e.get("state")))
' 2>/dev/null)
fi

# Temperatures (CPU Tctl, NVMe, GPU), whole degrees C
hot() { [ -n "$2" ] && [ "$2" -ge "$3" ] && problems+=("$1 temperature >=$3C"); }
# cpu_temp FILE: print the temperature. If it is over the limit, recheck every 5 s for TEMP_CPU_HOLD s and stop at the
# first reading more than 5 C below the limit (so hovering around the limit still alerts, a spike doesn't).
cpu_temp() {
  local t now waited=0
  t=$(( $(cat "$1" 2>/dev/null || echo 0) / 1000 ))
  if [ "$t" -ge "$TEMP_CPU_MAX" ]; then
    while [ "$waited" -lt "$TEMP_CPU_HOLD" ]; do
      sleep 5; waited=$((waited + 5))
      now=$(( $(cat "$1" 2>/dev/null || echo 0) / 1000 ))
      [ "$now" -lt $((TEMP_CPU_MAX - 5)) ] && { echo "$now"; return; }
    done
  fi
  echo "$t"
}
for h in /sys/class/hwmon/hwmon*; do
  case $(cat "$h/name" 2>/dev/null) in
    k10temp) hot CPU "$(cpu_temp "$h/temp1_input")" "$TEMP_CPU_MAX" ;;
    nvme) d=$(basename "$(readlink -f "$h/device")")
          lim=$TEMP_NVME_MAX
          if [ -z "$lim" ]; then
            w=$(( $(cat "$h/temp1_max" 2>/dev/null || echo 0) / 1000 ))
            if [ "$w" -ge 50 ] && [ "$w" -le 110 ]; then lim=$(( w - NVME_MARGIN )); else lim=70; fi
          fi
          hot "NVMe $d" "$(( $(cat "$h/temp1_input" 2>/dev/null || echo 0) / 1000 ))" "$lim" ;;
  esac
done
command -v nvidia-smi >/dev/null && hot GPU "$(timeout -k 5 20 nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -dc 0-9)" "$TEMP_GPU_MAX"

# Clock sync (systemd-timesyncd)
[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ] || problems+=("clock not NTP-synchronized")

# Backup age (backup-failure-notify already covers failed runs; this catches runs that never happened)
last=$(systemctl --user show backup.service -p ExecMainExitTimestamp --value)
res=$(systemctl --user show backup.service -p Result --value)
if [ -n "$last" ]; then
  age_h=$(( ( $(date +%s) - $(date -d "$last" +%s) ) / 3600 ))
  [ "$age_h" -ge "$BACKUP_MAX_H" ] && problems+=("no backup run in ${BACKUP_MAX_H}h")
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
  # (iconv drops a letter cut in half by tail -c; HA rejects invalid UTF-8)
  body=$(tail -c 900 "$PENDING" | iconv -c -f UTF-8 -t UTF-8 2>/dev/null | tr '"\\\n' "'/ ")
  T=$(cat "$HOME/.ha_token")
  if curl -sf -m 15 -X POST -H @<(printf 'Authorization: Bearer %s\n' "$T") -H "Content-Type: application/json" \
       -d "{\"title\":\"legion health\",\"message\":\"$body\"}" \
       http://localhost:8123/api/services/notify/${NOTIFY_SVC:-mobile_app_phone} >/dev/null; then
    echo "sent: $body"; : > "$PENDING"
  else
    echo "notify failed, kept pending: $body"
  fi
fi
exit 0
