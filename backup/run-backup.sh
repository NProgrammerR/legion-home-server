#!/bin/sh
# Nightly restic backup of legion's server data to the second NVMe (/mnt/backup).
# Runs restic in a container (no sudo on this host). Called by ~/.config/systemd/user/backup.service.
set -eu

REPO_DIR=/mnt/backup/restic
PW=/home/legion/backup/restic-password
IMAGE=restic/restic:0.18.1

# Refuse to run if the backup drive isn't mounted (would otherwise fill the system disk).
if ! mountpoint -q /mnt/backup; then
  echo "ERROR: /mnt/backup is not mounted; skipping backup" >&2
  exit 1
fi

restic() {
  sg docker -c "docker run --rm --user root --hostname legion \
    -v $REPO_DIR:/repo \
    -v $PW:/pw:ro \
    -v /home/legion:/home/legion:ro \
    -v /etc/fstab:/etc-host/fstab:ro \
    -e RESTIC_REPOSITORY=/repo -e RESTIC_PASSWORD_FILE=/pw \
    $IMAGE $*"
}

# Remove stale locks only (left by a killed run); active locks are kept.
restic unlock

# Small user-data folders added 2026-12-12 (fu-05). Only paths that still exist are
# passed: restic exits non-zero (incomplete snapshot) on a missing path, which would
# fail the whole nightly run. Secrets (.ssh, tokens, ~/datadog with its API key) are
# deliberately not listed here; that is the owner's call.
# android (2026-12-24, owner's call) includes the app signing keys; build output is excluded below.
OPTIONAL=""
for p in newsrank car y8-complaint print3d roomeq roborock-map claude-idle Videos update-logs android \
         .gitconfig .bashrc .profile; do
  if [ -e "/home/legion/$p" ]; then
    OPTIONAL="$OPTIONAL /home/legion/$p"
  fi
done

# shellcheck disable=SC2086  # $OPTIONAL is a space-separated path list (no spaces in paths)
restic backup --host legion --tag nightly --one-file-system \
  /home/legion/immich \
  /home/legion/homeassistant \
  /home/legion/home-assistant-stack \
  /home/legion/matter-server \
  /home/legion/syncthing \
  /home/legion/homepage \
  /home/legion/backup \
  /etc-host/fstab \
  /home/legion/scripts \
  /home/legion/nordicgreen \
  /home/legion/ask-claude \
  /home/legion/tvkiosk \
  /home/legion/.tvkiosk \
  /home/legion/qbittorrent \
  /home/legion/garmin-analysis \
  /home/legion/claude-rc \
  /home/legion/.config \
  /home/legion/.local/bin \
  /home/legion/.local/share/satellite-sounds \
  /home/legion/.claude/CLAUDE.md \
  /home/legion/.claude/settings.json \
  /home/legion/.claude/skills \
  /home/legion/.claude/projects/-home-legion-claude-rc/memory \
  $OPTIONAL \
  --exclude /home/legion/.tvkiosk/chrome \
  --exclude /home/legion/roomeq/.venv \
  --exclude /home/legion/newsrank/venv \
  --exclude /home/legion/.local/bin/uv \
  --exclude /home/legion/.config/google-chrome \
  --exclude "'*/__pycache__'" \
  --exclude /home/legion/immich/postgres \
  --exclude /home/legion/immich/library/thumbs \
  --exclude /home/legion/immich/library/encoded-video \
  --exclude /home/legion/backup/restic-password \
  --exclude "'/home/legion/android/*/build'" \
  --exclude "'/home/legion/android/*/app/build'" \
  --exclude "'/home/legion/android/*/.gradle'" \
  --exclude "'/home/legion/android/*/.kotlin'" \
  --exclude /home/legion/homeassistant/deps \
  --exclude /home/legion/homeassistant/tts \
  --exclude /home/legion/homeassistant/.cache \
  --exclude /home/legion/.local/bin/uv.old \
  --exclude "'/home/legion/homeassistant/*.log*'"

restic forget --host legion --group-by host --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune

# Sundays: verify repository integrity and re-read 5% of the stored data.
if [ "$(date +%u)" = 7 ]; then
  restic check --read-data-subset=5%
fi
