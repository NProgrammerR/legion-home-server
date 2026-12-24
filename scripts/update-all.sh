#!/bin/bash
# Monthly update of the legion server. Run by hand (with Claude), not on a timer.
#
#   update-all.sh            = --check: report what is out of date, change nothing
#   update-all.sh --apply    = back up, apt full-upgrade (incl. Docker), pull + recreate
#                              every compose stack and openwakeword, upgrade the Python
#                              apps (venvs, glances, uv tools, uv), health-check, notify the phone
#
# Report-only (need root or update themselves): Ollama, Claude Code, adb platform-tools,
# HA update entities (HACS, device firmware), pinned matterjs-server.
#
#   update-all.sh --apply --force = same, even if the risk check BLOCKs
#
# Both modes run update-risks.py first: preconditions (disk, power, backup, HA config check,
# container health), apt simulation, and the release notes of everything that would change
# (HA breaking changes matched to the integrations in use, Immich, images, uv, ...).
# BLOCK = --apply aborts; WARN = read before applying. Still skim HA/Immich notes yourself.
# Images that are pinned to a version (matterjs-server) are only reported, never bumped:
# change the tag in the compose file by hand.
# Log: ~/update-logs/update-<date>.log
set -uo pipefail

MODE=${1:---check}; FORCE=${2:-}
STACKS="home-assistant-stack immich homepage syncthing qbittorrent"
EXPECTED="homeassistant matter-server openwakeword immich_server immich_machine_learning immich_postgres immich_redis homepage dockerproxy syncthing qbittorrent"
MATTER_PROBE=light.kori_lamppu   # a Matter entity that should always be reachable
# Plain `docker run` containers (not in compose): name|image|run args. Recreated when the image changes.
SOLO=("openwakeword|rhasspy/wyoming-openwakeword|--restart unless-stopped -p 127.0.0.1:10400:10400 -p 192.168.1.X:10400:10400 IMG --preload-model hey_jarvis --threshold 0.3 --trigger-level 1")
# Parked containers (stopped AND restart policy "no", e.g. openwakeword/qbittorrent since 2026-12-22) are left alone:
# not updated, recreated or health-checked. Un-park: docker update --restart=unless-stopped NAME && docker start NAME
PARKED=" $(docker inspect -f '{{if and (eq .HostConfig.RestartPolicy.Name "no") (not .State.Running)}}{{.Name}}{{end}}' $EXPECTED 2>/dev/null | tr -d '/' | xargs) "
unparked() { local x o=(); for x in "$@"; do [[ "$PARKED" == *" ${x%%|*} "* ]] || o+=("$x"); done; [ ${#o[@]} -eq 0 ] || printf '%s\n' "${o[@]}"; }
STACKS=$(unparked $STACKS | xargs); EXPECTED=$(unparked $EXPECTED | xargs); mapfile -t SOLO < <(unparked "${SOLO[@]}")
[ -z "${PARKED// /}" ] || echo "Parked, skipped:$PARKED"
# Python venvs in ~/.local/share: venv|packages to upgrade (only these, plus deps they need)|user service to restart
PYAPPS=("whisper-gpu-venv|wyoming-faster-whisper|whisper-gpu"
        "nordicgreen-venv|requests websocket-client|"
        "media-venv|websocket-client|")
# wyoming-satellite is installed from git: reinstalled at the latest release tag when that is newer.
SAT_VENV=/home/legion/.local/share/satellite-venv; SAT_REPO=rhasspy/wyoming-satellite
UV=/home/legion/.local/bin/uv
T=$(cat /home/legion/.ha_token)
LOGDIR=/home/legion/update-logs; mkdir -p "$LOGDIR"
LOG="$LOGDIR/update-$(date +%F-%H%M).log"
PROBLEMS=()

say()    { echo "$*" | tee -a "$LOG"; }
notify() { curl -sf -m 20 -X POST -H @<(printf 'Authorization: Bearer %s\n' "$T") -H "Content-Type: application/json" \
             -d "{\"title\":\"$1\",\"message\":\"$(echo "$2" | tr '"\\\n' "'/ " | head -c 450 | iconv -c -f UTF-8 -t UTF-8 2>/dev/null)\"}" \
             http://localhost:8123/api/services/notify/mobile_app_phone >/dev/null; }
ha_version() { curl -s -m 5 -H @<(printf 'Authorization: Bearer %s\n' "$T") http://localhost:8123/api/config \
             | python3 -c 'import sys,json;print(json.load(sys.stdin)["version"])' 2>/dev/null || echo "?"; }
gh_latest()  { gh api "repos/$1/releases/latest" --jq .tag_name 2>/dev/null || echo "?"; }
pypi_latest() { curl -s -m 10 "https://pypi.org/pypi/$1/json" \
             | python3 -c 'import sys,json;print(json.load(sys.stdin)["info"]["version"])' 2>/dev/null || echo "?"; }
# Latest release within one major version (e.g. glances 4.x: Glances 5 changed the REST API to /api/5,
# which the Homepage glances widget (version: 4) can't read). Bump GLANCES_MAJOR once Homepage supports v5.
GLANCES_MAJOR=4
pypi_latest_major() { curl -s -m 10 "https://pypi.org/pypi/$1/json" | python3 -c '
import sys,json,re
m=sys.argv[1]; r=json.load(sys.stdin)["releases"]
v=[k for k,f in r.items() if k.split(".")[0]==m and re.fullmatch(r"[0-9.]+",k) and f and not all(x.get("yanked") for x in f)]
print(sorted(v,key=lambda x:[int(p) for p in x.split(".")])[-1] if v else "?")' "$2" 2>/dev/null || echo "?"; }
# ("?" = lookup failed: never counts as an update, else a failed GitHub/PyPI lookup would trigger an install of "?")
newer() { case "$1$2" in *'?'*) return 1;; esac; [ -n "$1" ] && [ -n "$2" ] && [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$2" ]; }  # is $2 newer than $1
pyver() { "$1/bin/python" -c "import importlib.metadata as m;print(m.version('$2'))" 2>/dev/null || echo "?"; }
venv_plan() {  # what upgrading would change in a venv ("" = nothing)
  local v=/home/legion/.local/share/$1 up=() p; shift
  for p in "$@"; do up+=(--upgrade-package "$p"); done
  "$UV" pip install -q --python "$v/bin/python" "${up[@]}" "$@" --dry-run 2>&1 | grep -E '^ [-+] '
}

# Images a stack's containers run vs. what the registry has now (no changes made).
all_images() {
  { for s in $STACKS; do
      ( cd /home/legion/$s && docker compose config --images ) 2>/dev/null
    done; for e in "${SOLO[@]}"; do echo "$e" | cut -d'|' -f2; done; } | sort -u
}
risk_check() {  # $1 = --post for the after-apt kernel/driver check
  say "== Risk check${1:+ (after apt)}"
  EXPECTED="$EXPECTED" MATTER_PROBE="$MATTER_PROBE" IMAGES="$(all_images)" PYAPPS="$(printf '%s\n' "${PYAPPS[@]}")" \
    /usr/bin/python3 -I /home/legion/scripts/update-risks.py ${1:-} 2>&1 | tee -a "$LOG"
  return "${PIPESTATUS[0]}"
}
check_images() {
  all_images | while read -r img; do
    cur=$(docker image inspect -f '{{index .RepoDigests 0}}' "$img" 2>/dev/null | cut -d@ -f2)
    new=$(docker buildx imagetools inspect "$img" --format '{{json .Manifest.Digest}}' 2>/dev/null | tr -d '"')
    if [ -z "$new" ]; then echo "  ?        $img (registry not reachable)"
    elif [ "$cur" = "$new" ]; then echo "  current  $img"
    else echo "  UPDATE   $img"; fi
  done
}

report_pending() {
  say "== Pending ($(date '+%F %T'))"
  sudo -n /usr/bin/apt update >/dev/null 2>&1
  n=$(apt list --upgradable 2>/dev/null | grep -vc Listing)
  say "apt: $n upgradable"; apt list --upgradable 2>/dev/null | grep -v Listing | cut -d/ -f1 | sed 's/^/  /' | tee -a "$LOG"
  say "Home Assistant: running $(ha_version), latest release $(gh_latest home-assistant/core)"
  say "matterjs-server (pinned): running $(docker inspect -f '{{.Config.Image}}' matter-server | cut -d: -f2), latest release $(gh_latest matter-js/matterjs-server)"
  say "Immich: latest release $(gh_latest immich-app/immich) (compose tracks the v3 tag)"
  say "Images:"; check_images | tee -a "$LOG"
  say "Python apps:"
  for a in "${PYAPPS[@]}"; do
    IFS='|' read -r v pk svc <<<"$a"
    plan=$(venv_plan "$v" $pk | tr '\n' ' ')
    say "  $v ($pk): ${plan:-current}"
  done
  si=$(pyver "$SAT_VENV" wyoming-satellite); sl=$(gh_latest $SAT_REPO)
  newer "$si" "${sl#v}" && say "  satellite-venv (wyoming-satellite): UPDATE $si -> $sl" || say "  satellite-venv (wyoming-satellite): current ($si, latest $sl)"
  gi=$(python3 -m pip show glances 2>/dev/null | awk '/^Version/{print $2}'); gl=$(pypi_latest_major glances $GLANCES_MAJOR)
  newer "$gi" "$gl" && say "  glances (pip --user): UPDATE $gi -> $gl" || say "  glances (pip --user): current ($gi)"
  "$UV" tool list 2>/dev/null | grep -v '^-' | while read -r t tv; do
    tl=$(pypi_latest "$t"); newer "${tv#v}" "$tl" && say "  uv tool $t: UPDATE ${tv#v} -> $tl" || say "  uv tool $t: current (${tv#v})"
  done
  ui=$("$UV" --version | awk '{print $2}'); ul=$(gh_latest astral-sh/uv)
  newer "$ui" "$ul" && say "  uv: UPDATE $ui -> $ul" || say "  uv: current ($ui)"
  say "Report only (update by hand):"
  # (ollama --version also prints "could not connect" warnings when the service is off: take the version line)
  oi=$(ollama --version 2>/dev/null | awk '/version/{v=$NF} END{print v}'); ol=$(gh_latest ollama/ollama)
  newer "$oi" "${ol#v}" && say "  Ollama: $oi -> $ol available (needs root: curl -fsSL https://ollama.com/install.sh | sh)" || say "  Ollama: current ($oi)"
  say "  Claude Code: $(/home/legion/.local/bin/claude --version 2>/dev/null | awk '{print $1}') (updates itself)"
  say "  adb platform-tools: $(/home/legion/.local/platform-tools/adb version 2>/dev/null | awk '/^Version/{print $2}')"
  hu=$(curl -s -m 10 -H @<(printf 'Authorization: Bearer %s\n' "$T") http://localhost:8123/api/states | python3 -c '
import sys,json
for s in json.load(sys.stdin):
    if s["entity_id"].startswith("update.") and s["state"]=="on":
        a=s["attributes"]; print("   ", a.get("friendly_name",s["entity_id"]), a.get("installed_version"), "->", a.get("latest_version"))' 2>/dev/null)
  say "  HA update entities with an update: ${hu:+
$hu}${hu:-none}"
  [ -f /var/run/reboot-required ] && say "A reboot is required (kernel/libc update installed earlier)."
}

health_check() {
  say "== Health check"
  for i in $(seq 1 60); do
    code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' -H @<(printf 'Authorization: Bearer %s\n' "$T") http://localhost:8123/api/)
    [ "$code" = 200 ] && break; sleep 10
  done
  sleep 60   # let healthchecks settle
  [ "$code" = 200 ] && say "HA API: OK ($(ha_version))" || { say "HA API: FAILED ($code)"; PROBLEMS+=("HA API $code"); }
  for c in $EXPECTED; do
    st=$(docker inspect -f '{{.State.Status}}{{if .State.Health}}/{{.State.Health.Status}}{{end}}' "$c" 2>/dev/null || echo missing)
    say "  $c: $st"
    case $st in running|running/healthy) ;; *) PROBLEMS+=("$c $st");; esac
  done
  ms=$(curl -s -m 5 -H @<(printf 'Authorization: Bearer %s\n' "$T") http://localhost:8123/api/states/$MATTER_PROBE \
       | python3 -c 'import sys,json;print(json.load(sys.stdin)["state"])' 2>/dev/null || echo "?")
  case $ms in on|off) say "Matter: $MATTER_PROBE is $ms (reachable through matter-server)";;
              *) say "Matter: $MATTER_PROBE is $ms"; PROBLEMS+=("matter: $MATTER_PROBE $ms");; esac
  for u in $(systemctl --failed --no-legend --plain | awk '{print $1}'); do PROBLEMS+=("failed: $u"); done
  for u in $(systemctl --user --failed --no-legend --plain | awk '{print $1}'); do PROBLEMS+=("failed (user): $u"); done
}

if [ "$MODE" = "--check" ]; then
  report_pending
  risk_check
  say "(check only, nothing changed. Log: $LOG)"
  exit 0
fi
[ "$MODE" = "--apply" ] || { echo "usage: $0 [--check|--apply]"; exit 2; }

say "== Update run $(date '+%F %T')"
report_pending
risk_check; rc=$?
WARNS=$(grep -c '^WARN:' "$LOG")
if [ $rc -eq 2 ] && [ "$FORCE" != "--force" ]; then
  say "ABORT: risk check BLOCKed (see above). Fix it, or rerun with --apply --force."
  notify "legion update aborted" "$(grep '^BLOCK:' "$LOG" | cut -c8- | tr '\n' ';')"; exit 1
fi
BEFORE_HA=$(ha_version)

# 1. Backup first. Refuse to continue without it.
mountpoint -q /mnt/backup || { say "ABORT: /mnt/backup not mounted"; notify "legion update aborted" "/mnt/backup not mounted"; exit 1; }
say "== restic backup"
START=$(date '+%F %T')
if ! systemctl --user start backup.service; then
  say "ABORT: backup failed"; notify "legion update aborted" "backup.service failed"; exit 1
fi
journalctl --user -u backup.service --since "$START" --no-pager -o cat | grep -E 'snapshot .* saved' | tail -1 | tee -a "$LOG"

# 2. OS packages, Docker included (upgrading docker-ce restarts every container).
# sudoers only allows exact apt forms plus "apt install *", so upgrade via install --only-upgrade
# (that form accepts --force-confold, which keeps locally edited config files without prompting).
say "== apt upgrade"
sudo -n /usr/bin/apt update >>"$LOG" 2>&1 || PROBLEMS+=("apt update failed")
PKGS=$(apt list --upgradable 2>/dev/null | grep -v Listing | cut -d/ -f1 | tr '\n' ' ')
if [ -n "$PKGS" ]; then
  say "upgrading: $PKGS"
  if ! sudo -n /usr/bin/apt install --only-upgrade -y -o Dpkg::Options::=--force-confdef \
         -o Dpkg::Options::=--force-confold $PKGS >>"$LOG" 2>&1; then
    PROBLEMS+=("apt upgrade failed (see log)")
  fi
  left=$(apt list --upgradable 2>/dev/null | grep -vc Listing)
  [ "$left" -gt 0 ] && say "still upgradable after run: $left (held back or needs new packages)"
fi
for i in $(seq 1 30); do docker info >/dev/null 2>&1 && break; sleep 5; done
risk_check --post; tail -3 "$LOG" | grep -q 'NVIDIA module missing' && PROBLEMS+=("NVIDIA module missing for the new kernel: don't reboot")

# 3-pre. Record every running container's image digest so a bad release can be rolled back
# (edit the compose image to repo@sha256:... and `docker compose up -d`; pullable even after prune).
ROLLBACK="$LOGDIR/rollback-$(date +%F-%H%M).txt"
for c in $(docker ps --format '{{.Names}}'); do
  printf '%s\t%s\t%s\n' "$c" "$(docker inspect -f '{{.Config.Image}}' "$c")" \
    "$(docker image inspect -f '{{join .RepoDigests " "}}' "$(docker inspect -f '{{.Image}}' "$c")")"
done > "$ROLLBACK" 2>>"$LOG"
say "image digests before update: $ROLLBACK"

# 3. Containers: pull and recreate the ones whose image changed.
for s in $STACKS; do
  say "== $s"
  ( cd /home/legion/$s && docker compose pull -q && docker compose up -d --remove-orphans ) >>"$LOG" 2>&1 \
    || PROBLEMS+=("$s: pull/up failed")
done

# 3b. Plain docker-run containers: pull, recreate if the image changed (old one kept until the new runs).
for e in "${SOLO[@]}"; do
  IFS='|' read -r name img args <<<"$e"
  say "== $name"
  docker pull -q "$img" >>"$LOG" 2>&1 || { PROBLEMS+=("$name: pull failed"); continue; }
  [ "$(docker inspect -f '{{.Image}}' "$name" 2>/dev/null)" = "$(docker image inspect -f '{{.Id}}' "$img")" ] && { say "current"; continue; }
  docker rename "$name" "$name-old" && docker stop "$name-old" >>"$LOG" 2>&1
  if docker run -d --name "$name" ${args/IMG/$img} >>"$LOG" 2>&1; then
    docker rm "$name-old" >>"$LOG" 2>&1; say "recreated"
  else
    docker rm -f "$name" >/dev/null 2>&1; docker rename "$name-old" "$name"; docker start "$name" >>"$LOG" 2>&1
    PROBLEMS+=("$name: recreate failed, old container restored")
  fi
done

# 3c. Python apps. Versions before/after are logged so a bad upgrade can be pinned back.
RESTART=()
for a in "${PYAPPS[@]}"; do
  IFS='|' read -r v pk svc <<<"$a"
  plan=$(venv_plan "$v" $pk); [ -z "$plan" ] && continue
  say "== $v"; echo "$plan" | tee -a "$LOG"
  up=(); for p in $pk; do up+=(--upgrade-package "$p"); done
  "$UV" pip install -q --python "/home/legion/.local/share/$v/bin/python" "${up[@]}" $pk >>"$LOG" 2>&1 \
    && { [ -z "$svc" ] || RESTART+=("$svc"); } || PROBLEMS+=("$v: upgrade failed")
done
si=$(pyver "$SAT_VENV" wyoming-satellite); sl=$(gh_latest $SAT_REPO)
if newer "$si" "${sl#v}"; then
  say "== wyoming-satellite $si -> $sl"
  "$UV" pip install -q --python "$SAT_VENV/bin/python" "wyoming-satellite @ git+https://github.com/$SAT_REPO.git@$sl" >>"$LOG" 2>&1 \
    && RESTART+=(wyoming-satellite) || PROBLEMS+=("wyoming-satellite: upgrade failed")
fi
gi=$(python3 -m pip show glances 2>/dev/null | awk '/^Version/{print $2}'); gl=$(pypi_latest_major glances $GLANCES_MAJOR)
if newer "$gi" "$gl"; then
  say "== glances $gi -> $gl"
  python3 -m pip install -q --user --upgrade --break-system-packages "glances==$gl" >>"$LOG" 2>&1 \
    && RESTART+=(glances-web) || PROBLEMS+=("glances: upgrade failed")
fi
say "== uv tools"; "$UV" tool upgrade --all >>"$LOG" 2>&1 || PROBLEMS+=("uv tool upgrade failed")
ui=$("$UV" --version | awk '{print $2}'); ul=$(gh_latest astral-sh/uv)
if newer "$ui" "$ul"; then
  say "== uv $ui -> $ul"
  d=$(mktemp -d); f=uv-x86_64-unknown-linux-gnu.tar.gz; u=https://github.com/astral-sh/uv/releases/download/$ul/$f
  if curl -sfL -m 120 -o "$d/$f" "$u" && curl -sfL -m 30 -o "$d/$f.sha256" "$u.sha256" \
     && ( cd "$d" && sha256sum -c "$f.sha256" >/dev/null ) && tar -xzf "$d/$f" -C "$d"; then
    cp "$UV" "$UV.old" && install -m 755 "$d/uv-x86_64-unknown-linux-gnu/uv" "$UV" && say "uv now $("$UV" --version)"
  else PROBLEMS+=("uv: download/verify failed"); fi
  rm -rf "$d"
fi
for svc in "${RESTART[@]}"; do
  # don't start a service that was deliberately stopped (e.g. wyoming-satellite, off since 2026-12-11)
  systemctl --user is-active -q "$svc" || { say "upgraded $svc but not restarting it (was not running)"; continue; }
  systemctl --user restart "$svc"; sleep 5
  systemctl --user is-active -q "$svc" && say "restarted $svc: active" || PROBLEMS+=("$svc not active after upgrade")
done

# 4. Check everything came back.
health_check

# 5. Remove image layers that have been unused for 30+ days (last month's stay for rollback).
docker image prune -f --filter until=720h >>"$LOG" 2>&1

[ -f /var/run/reboot-required ] && say "Reboot required to finish (ask before rebooting)."
AFTER_HA=$(ha_version)
say "== Done: ${#PROBLEMS[@]} problem(s)"; for p in "${PROBLEMS[@]}"; do say "  - $p"; done
if [ ${#PROBLEMS[@]} -eq 0 ]; then
  notify "legion updated: all OK" "HA $BEFORE_HA -> $AFTER_HA, all containers up. $WARNS risk warning(s) were reported. Log: $LOG"
else
  notify "legion update: ${#PROBLEMS[@]} problem(s)" "$(printf '%s; ' "${PROBLEMS[@]}") Log: $LOG"
  exit 1
fi
