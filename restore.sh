#!/usr/bin/env bash
# Restore helpers. The full procedure (new server) is in README.md.
#
#   restore.sh snapshots                         list snapshots (tags: nightly = docker, home)
#   restore.sh home [snapshot] [--in-place]      restore the home dir into ~/backuper-restore/home-<snapshot>,
#                                                or with --in-place over $HOME (new server)
#   restore.sh docker-data [snapshot]            put back every bind dir and volume of the docker
#                                                snapshot (containers using them must not run)
#   restore.sh verify [snapshot]                 compare git repos with the manifest of a snapshot
#   restore.sh ls [snapshot]                     list units in a docker snapshot (default: latest)
#   restore.sh fetch <unit> [snapshot] [target]  restore one unit into target
#                                                (default: ~/backuper-restore/<snapshot>)
#   restore.sh push-volume <dir> <volume>        replace a volume's contents with <dir>;
#                                                every container using it must be stopped
set -euo pipefail

BASE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$BASE/config.sh"
export PATH="$HOME/.local/bin:$PATH"

usage() { sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

# "latest" means the latest snapshot with the given tag, not of any kind.
snap_args() { if [[ $1 == latest ]]; then echo "latest --tag $2 --host $RESTIC_HOST"; else echo "$1"; fi; }

# snap_id <snapshot|latest> <tag>: short id of the snapshot.
snap_id() {
  if [[ $1 == latest ]]; then
    restic snapshots --tag "$2" --host "$RESTIC_HOST" --latest 1 --json | jq -r '.[-1].short_id // empty'
  else
    echo "$1"
  fi
}

confirm() { local ok; read -rp "$1 [y/N] " ok; [[ $ok == y ]]; }

# push_dir <src dir> <docker -v target>: replaces the target's contents with <src>
# as root and applies the original owners from .backuper-owners.
push_dir() {
  docker run --rm --network none -v "$2:/dst" -v "$(cd "$1" && pwd):/src:ro" alpine:3.21 sh -c '
    find /dst -mindepth 1 -delete
    cp -a /src/. /dst/
    rm -f /dst/.backuper-owners
    if [ -f /src/.backuper-owners ]; then
      cd /dst && while read -r owner path; do chown -h "$owner" "$path"; done </src/.backuper-owners
    fi'
}

# fetch_docker <snapshot> [subdir]: restores a docker snapshot (or only one top-level
# dir of it, e.g. _host) into ~/backuper-restore and prints the staging root there.
fetch_docker() {
  local snap=${1:-latest} sub=${2:-} id dir
  id=$(snap_id "$snap" nightly)
  [[ -n $id ]] || { echo "no docker snapshot found" >&2; exit 1; }
  dir="$HOME/backuper-restore/docker-$id${sub:+-$sub}"
  if [[ ! -d $dir$STAGING ]]; then
    restic restore "$id" --target "$dir" ${sub:+--include "$STAGING/$sub"} >&2
  fi
  echo "$dir$STAGING"
}

cmd=${1:-}
case $cmd in
  snapshots)
    restic snapshots --host "$RESTIC_HOST"
    ;;

  home)
    snap=latest in_place=0
    for a in "${@:2}"; do
      if [[ $a == --in-place ]]; then in_place=1; else snap=$a; fi
    done
    id=$(snap_id "$snap" home)
    [[ -n $id ]] || { echo "no home snapshot found" >&2; exit 1; }
    if ((in_place)); then
      echo "Restores snapshot $id over $HOME: files from the snapshot replace the ones here,"
      echo "files that are not in the snapshot are left alone."
      confirm "Continue?" || exit 1
      restic restore "$id" --target /
    else
      target="$HOME/backuper-restore/home-$id"
      restic restore "$id" --target "$target"
      echo "restored to $target$HOME"
    fi
    ;;

  docker-data)
    root=$(fetch_docker "${2:-latest}")
    manifest="$root/_host/meta/mounts.tsv"
    [[ -f $manifest ]] || { echo "no mounts.tsv in this snapshot (made before 2026-12-16)" >&2; exit 1; }
    echo "From $root:"
    grep -v '^#' "$manifest" | awk -F'\t' '{ printf "  %-7s %s  <-  %s\n", $1, $2, $3 }'
    # Volumes or dirs in use by running containers would be changed under them.
    declare -A in_use=()
    while IFS= read -r m; do in_use[$m]=1; done < <(docker ps -q | xargs -r docker inspect |
      jq -r '.[].Mounts[] | if .Type == "volume" then .Name else .Source end')
    busy=()
    while IFS=$'\t' read -r type src rel cname dest; do
      [[ -n ${in_use[$src]:-} ]] && busy+=("$src")
    done < <(grep -v '^#' "$manifest")
    if ((${#busy[@]})); then
      echo "In use by running containers, stop them first:" >&2
      printf '  %s\n' "${busy[@]}" >&2
      exit 1
    fi
    confirm "Replace the contents of all of these?" || exit 1
    anon=()
    while IFS=$'\t' read -r type src rel cname dest; do
      # An anonymous volume gets a new random name when the container is created
      # again, so it can only be filled after docker compose up.
      if [[ $type == volume && $src =~ ^[0-9a-f]{64}$ ]]; then
        anon+=("$cname $dest: after compose up, stop it and run ./restore.sh push-volume $root/$rel \$(docker inspect $cname --format '{{range .Mounts}}{{if eq .Destination \"$dest\"}}{{.Name}}{{end}}{{end}}')")
        continue
      fi
      if [[ $type == volume ]]; then
        if ! docker volume inspect "$src" >/dev/null 2>&1; then
          # Same labels as before, so docker compose adopts the volume as its own.
          labels=()
          meta="$root/${rel%%/data/*}/meta/volume.$src.json"
          if [[ -f $meta ]]; then
            while IFS= read -r l; do labels+=(--label "$l"); done \
              < <(jq -r '.[0].Labels // {} | to_entries[] | "\(.key)=\(.value)"' "$meta")
          fi
          docker volume create "${labels[@]}" "$src" >/dev/null
        fi
        push_dir "$root/$rel" "$src"
      else
        mkdir -p "$src"
        push_dir "$root/$rel" "$src"
      fi
      echo "ok  $type $src"
    done < <(grep -v '^#' "$manifest")
    if ((${#anon[@]})); then
      echo
      echo "Anonymous volumes, skipped:"
      printf '  %s\n' "${anon[@]}"
    fi
    dumps=$(cd "$root" && find . -path '*/db/*.pg_dumpall.sql' | sort)
    if [[ -n $dumps ]]; then
      echo
      echo "Postgres: data dirs are not in the backup, load the dumps into the empty databases."
      echo "For each one: docker compose up -d <db service>, then"
      while read -r d; do
        c=$(basename "$d" .pg_dumpall.sql)
        echo "  docker exec -i $c psql -U <POSTGRES_USER> -d postgres < $root/${d#./}"
      done <<<"$dumps"
    fi
    ;;

  verify)
    root=$(fetch_docker "${2:-latest}" _host)
    manifest="$root/_host/workspace/repos.tsv"
    [[ -f $manifest ]] || { echo "no repos.tsv in this snapshot (made before 2026-12-16)" >&2; exit 1; }
    bad=0 total=0
    while IFS=$'\t' read -r path branch head _up _ahead _behind _local changed untracked stashes inb url; do
      [[ $path == \#* ]] && continue
      total=$((total + 1))
      if [[ $inb != yes ]]; then
        [[ -e $path ]] || { echo "MISSING (not in home snapshot, clone it: $url @ $head)  $path"; bad=$((bad + 1)); }
        continue
      fi
      if [[ ! -e $path ]]; then echo "MISSING  $path"; bad=$((bad + 1)); continue; fi
      now_head=$(git -C "$path" rev-parse -q --verify HEAD 2>/dev/null || echo none)
      now_branch=$(git -C "$path" branch --show-current 2>/dev/null)
      now_changed=$(git -C "$path" status --porcelain --untracked-files=no 2>/dev/null | wc -l)
      now_untracked=$(git -C "$path" ls-files --others --exclude-standard 2>/dev/null | wc -l)
      now_stashes=$(git -C "$path" stash list 2>/dev/null | wc -l)
      diff=""
      [[ $now_head == "$head" ]] || diff+=" head ${head:0:8}->${now_head:0:8}"
      [[ ${now_branch:-(detached)} == "$branch" ]] || diff+=" branch $branch->${now_branch:-(detached)}"
      [[ $now_changed == "$changed" ]] || diff+=" changed $changed->$now_changed"
      [[ $now_untracked == "$untracked" ]] || diff+=" untracked $untracked->$now_untracked"
      [[ $now_stashes == "$stashes" ]] || diff+=" stashes $stashes->$now_stashes"
      if [[ -n $diff ]]; then echo "DIFF    $path:$diff"; bad=$((bad + 1)); fi
    done <"$manifest"
    echo "$total repos, $bad differ from the snapshot"
    ((bad == 0))
    ;;

  ls)
    # shellcheck disable=SC2046
    restic ls $(snap_args "${2:-latest}" nightly) "$STAGING" |
      awk -F/ -v d="$(tr -cd / <<<"$STAGING" | wc -c)" 'NF == d + 2 { print $NF }'
    ;;

  fetch)
    unit=${2:?unit}
    snap=${3:-latest}
    target=${4:-$HOME/backuper-restore/$snap}
    # shellcheck disable=SC2046
    restic restore $(snap_args "$snap" nightly) --target "$target" --include "$STAGING/$unit"
    echo "restored to $target$STAGING/$unit"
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
    confirm "Replace all contents of volume $vol with $src?" || exit 1
    push_dir "$src" "$vol"
    echo "volume $vol restored"
    ;;

  *) usage ;;
esac
