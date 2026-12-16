#!/usr/bin/env bash
# One-time setup: password, helper image, restic repo, systemd user timer.
# Safe to run again.
set -euo pipefail

BASE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$BASE/config.sh"
export PATH="$HOME/.local/bin:$PATH"

command -v restic >/dev/null || { echo "restic not found in PATH (expected ~/.local/bin/restic)" >&2; exit 1; }

mkdir -p "$(dirname "$RESTIC_PASSWORD_FILE")"
chmod 700 "$(dirname "$RESTIC_PASSWORD_FILE")"
if [[ ! -s $RESTIC_PASSWORD_FILE ]]; then
  (umask 077; openssl rand -base64 32 >"$RESTIC_PASSWORD_FILE")
  echo "generated $RESTIC_PASSWORD_FILE: save its contents in your password manager,"
  echo "without it the backups cannot be decrypted"
fi
[[ -s $NOTIFY_TOKEN_FILE ]] || echo "warning: no notificator token in $NOTIFY_TOKEN_FILE, notifications are off"

docker build -q -t "$HELPER_IMAGE" "$BASE/helper" >/dev/null
echo "built $HELPER_IMAGE"

if restic cat config >/dev/null 2>&1; then
  echo "restic repo exists: $RESTIC_REPOSITORY"
else
  restic init
fi

units="$HOME/.config/systemd/user"
mkdir -p "$units"
cp "$BASE"/systemd/*.service "$BASE"/systemd/*.timer "$units/"
systemctl --user daemon-reload
systemctl --user enable --now backuper.timer pcie-monitor.timer
systemctl --user list-timers backuper.timer pcie-monitor.timer --no-pager
