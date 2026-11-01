#!/usr/bin/env bash
# Restore helpers. See README.md for the full procedure.
#
#   restore.sh snapshots                         list snapshots
#   restore.sh ls [snapshot]                     list units in a snapshot (default: latest)
#   restore.sh fetch <unit> [snapshot] [target]  restore one unit into target
#                                                (default: ~/backuper-restore/<snapshot>)
#   restore.sh push-volume <dir> <volume>        replace a volume's contents with <dir>;
#                                                every container using it must be stopped
set -euo pipefail

BASE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$BASE/config.sh"
export PATH="$HOME/.local/bin:$PATH"

usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

cmd=${1:-}
case $cmd in
  snapshots)
    restic snapshots --host "$RESTIC_HOST"
    ;;
  ls)
    restic ls "${2:-latest}" "$STAGING" | awk -F/ -v d="$(tr -cd / <<<"$STAGING" | wc -c)" 'NF == d + 2 { print $NF }'
    ;;
  fetch)
    unit=${2:?unit}
    snap=${3:-latest}
    target=${4:-$HOME/backuper-restore/$snap}
    restic restore "$snap:$STAGING" --target "$target" --include "/$unit"
    echo "restored to $target/$unit"
    echo "  config/fs/  files at their original absolute paths"
    echo "  data/<container>/<mount>/  volume and bind dir contents"
    echo "  db/  database dumps"
    ;;
  push-volume)
    src=${2:?dir}
    vol=${3:?volume}
    [[ -d $src ]] || { echo "no such dir: $src" >&2; exit 1; }
    busy=$(docker ps -q --filter "volume=$vol")
    [[ -z $busy ]] || { echo "volume $vol is used by running containers: $busy; stop them first" >&2; exit 1; }
    docker volume inspect "$vol" >/dev/null 2>&1 || docker volume create "$vol" >/dev/null
    read -rp "Replace all contents of volume $vol with $src? [y/N] " ok
    [[ $ok == y ]] || exit 1
    # Original owners come from the .backuper-owners manifest written at backup time.
    docker run --rm -v "$vol:/dst" -v "$(cd "$src" && pwd):/src:ro" alpine:3.21 sh -c '
      find /dst -mindepth 1 -delete
      cp -a /src/. /dst/
      rm -f /dst/.backuper-owners
      if [ -f /src/.backuper-owners ]; then
        cd /dst && while read -r owner path; do chown -h "$owner" "$path"; done </src/.backuper-owners
      fi'
    echo "volume $vol restored"
    ;;
  *) usage ;;
esac
