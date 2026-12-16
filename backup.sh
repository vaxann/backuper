#!/usr/bin/env bash
# Nightly backup of Docker container configs and data to the NAS (restic over SFTP).
#
# Two snapshots per run: "nightly" (docker configs, volume copies, db dumps,
# machine manifests from the staging dir) and "home" (the whole home dir, see
# HOME_EXCLUDES in config.sh).
#
#   backup.sh            full run: collect, upload, retention, weekly check
#   backup.sh --dry-run  collect into the staging dir only, no upload
set -euo pipefail

BASE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$BASE/config.sh"
source "$BASE/lib/common.sh"
source "$BASE/lib/collect.sh"
source "$BASE/lib/workspace.sh"
export PATH="$HOME/.local/bin:$PATH"

DRY_RUN=0
[[ ${1:-} == --dry-run ]] && DRY_RUN=1

mkdir -p "$STATE_DIR"
exec 9>"$STATE_DIR/lock"
flock -n 9 || { log "another backup is running"; exit 1; }

START=$(date +%s)
declare -A SEEN_MOUNTS=()

on_exit() {
  local rc=$?
  if ((rc != 0)) && ((${#ERRORS[@]} == 0)); then
    ERRORS+=("backup.sh exited with code $rc")
  fi
  if ((${#ERRORS[@]})) && ((DRY_RUN == 0)); then
    notify high "Backup dev-server: errors (${#ERRORS[@]})" "$(printf -- '- %s\n' "${ERRORS[@]}" | head -c 3500)"
  fi
}
trap on_exit EXIT

# A failed helper run can leave files the backup user cannot delete; remove
# them as root through a throwaway container.
clean_staging() {
  rm -rf "$STAGING" 2>/dev/null && return
  log "staging has files we cannot delete, removing through docker"
  docker run --rm --network none -v "$STATE_DIR:/state" alpine:3.21 rm -rf /state/staging
  [[ ! -e $STAGING ]] || { fail "cannot clean $STAGING"; exit 1; }
}

# --- collect -----------------------------------------------------------------
log "staging: $STAGING"
clean_staging

free_gb=$(df --output=avail -BG "$STATE_DIR" | tail -n1 | tr -dc 0-9)
if ((free_gb < MIN_FREE_GB)); then
  fail "only ${free_gb}G free on $(df --output=target "$STATE_DIR" | tail -n1), need ${MIN_FREE_GB}G"
  exit 1
fi

mkdir -p "$STAGING/_host/meta"
chmod 700 "$STAGING"
printf '# type\tsource (volume name or host dir)\tpath in snapshot\tcontainer\tmount point\n' \
  >"$STAGING/_host/meta/mounts.tsv"

# Rebuilt every run (cached, ~1s) so edits to helper/snapshot.sh take effect.
docker build -q -t "$HELPER_IMAGE" "$BASE/helper" >/dev/null || { fail "helper image build failed"; exit 1; }

# Group containers by compose working dir (one project can live in several dirs,
# e.g. a worktree). Containers without compose labels go to standalone_<name>.
declare -A UNIT_DIR=() UNIT_FILES=() UNIT_CONTAINERS=()
while IFS=$'\t' read -r id name project wdir files; do
  if [[ -n $project ]] && [[ " ${SKIP_PROJECTS[*]} " == *" $project "* ]]; then
    log "skip $name (project $project)"
    continue
  fi
  for glob in "${SKIP_WORKDIRS[@]}"; do
    # shellcheck disable=SC2053
    [[ -n $wdir && $wdir == $glob ]] && { log "skip $name ($wdir)"; continue 2; }
  done
  if [[ -n $wdir ]]; then unit=$(unit_name "$wdir"); else unit="standalone_$name"; fi
  UNIT_DIR[$unit]=$wdir
  UNIT_FILES[$unit]=$files
  UNIT_CONTAINERS[$unit]+="$id "
done < <(docker ps -aq | xargs docker inspect | jq -r '.[] | [
    .Id, (.Name | ltrimstr("/")),
    (.Config.Labels["com.docker.compose.project"] // ""),
    (.Config.Labels["com.docker.compose.project.working_dir"] // ""),
    (.Config.Labels["com.docker.compose.project.config_files"] // "")
  ] | @tsv')

for unit in $(printf '%s\n' "${!UNIT_CONTAINERS[@]}" | sort); do
  log "== $unit"
  udir="$STAGING/$unit"
  mkdir -p "$udir"
  if [[ -n ${UNIT_DIR[$unit]} ]]; then
    collect_unit_configs "$udir" "${UNIT_DIR[$unit]}" "${UNIT_FILES[$unit]}"
  fi
  for id in ${UNIT_CONTAINERS[$unit]}; do collect_container "$id" "$udir"; done
done

log "== host"
collect_global
collect_repos "$STAGING/_host/workspace"
collect_system "$STAGING/_host/system"
printf '%s\n' "${ERRORS[@]}" "${WARNINGS[@]}" >"$STAGING/_host/meta/collect-problems.txt"

SIZE=$(du -sh "$STAGING" | cut -f1)
log "collected $SIZE in $(($(date +%s) - START))s"

if ((DRY_RUN)); then
  log "dry run: staging left in $STAGING"
  exit 0
fi

# --- upload ------------------------------------------------------------------
log "== restic backup"
summary=$(restic backup --host "$RESTIC_HOST" --tag nightly --json --quiet "$STAGING" | tail -n1) ||
  { fail "restic backup failed"; exit 1; }
added=$(jq -r '.data_added_packed // .data_added' <<<"$summary" | numfmt --to=iec)
snap=$(jq -r '.snapshot_id[0:8]' <<<"$summary")
log "snapshot $snap, added $added"

home_line=""
if ((HOME_BACKUP)); then
  log "== restic backup $HOME"
  if backup_home; then
    log "home snapshot $HOME_SNAP, added $HOME_ADDED"
    home_line=" Home: \`$HOME_SNAP\`, uploaded $HOME_ADDED."
  fi
fi

log "== restic forget --prune"
restic forget --host "$RESTIC_HOST" --keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY" \
  --keep-monthly "$KEEP_MONTHLY" --prune --quiet || fail "restic forget/prune failed"

if [[ $(date +%u) == "$CHECK_WEEKDAY" ]]; then
  log "== restic check"
  restic check --read-data-subset="$CHECK_READ_SUBSET" --quiet || fail "restic check found problems"
fi

clean_staging
repo_size=$(restic stats --mode raw-data --json --quiet | jq -r '.total_size' | numfmt --to=iec)
duration=$(($(date +%s) - START))
log "done in ${duration}s, repo $repo_size"

if ((${#ERRORS[@]} == 0)) && ((NOTIFY_ON_SUCCESS)); then
  body="Docker: \`$snap\`, collected $SIZE, uploaded $added.$home_line Repo $repo_size, ${duration}s."
  if ((${#WARNINGS[@]})); then
    body+=$'\n\nWarnings:\n'$(printf -- '- %s\n' "${WARNINGS[@]}")
  fi
  notify low "Backup dev-server: OK" "$body"
fi
((${#ERRORS[@]} == 0))
