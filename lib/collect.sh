# Collectors: each one writes into the staging tree and reports failures with fail().

# copy_host_path <abs path> <dest root>: copies a host file or dir, keeping its
# absolute path under <dest root> (so restore is "copy back to the same place").
copy_host_path() {
  local src=$1 root=$2
  [[ -e $src ]] || { fail "missing path: $src"; return; }
  mkdir -p "$root"
  cp -a --parents "$src" "$root/" || fail "copy failed: $src"
}

# collect_unit_configs <unit dir> <working dir> <compose files (comma-separated)>
collect_unit_configs() {
  local udir=$1 wdir=$2 files=$3 root f
  local -a prune=() list=()
  local fs="$udir/config/fs"

  # A project started from a dir that is gone (e.g. a removed git worktree) keeps
  # running; its containers and data are still backed up, only the files are lost.
  if [[ ! -d $wdir ]]; then
    warn "compose dir is gone: $wdir"
    return
  fi
  IFS=',' read -ra list <<<"$files"
  for f in "${list[@]}"; do copy_host_path "$f" "$fs"; done

  # .env files anywhere in the project's repo (services often keep them in subdirs).
  root=$(git -C "$wdir" rev-parse --show-toplevel 2>/dev/null || echo "$wdir")
  for f in "${ENV_SEARCH_PRUNE[@]}"; do prune+=(-name "$f" -o); done
  while IFS= read -r -d '' f; do
    copy_host_path "$f" "$fs"
  done < <(find "$root" -maxdepth "$ENV_SEARCH_DEPTH" -type d \( "${prune[@]}" -false \) -prune \
             -o -type f \( -name '.env' -o -name '.env.*' \) -print0 2>/dev/null)

  if git -C "$root" rev-parse 2>/dev/null; then
    mkdir -p "$udir/meta"
    {
      echo "repo: $root"
      git -C "$root" remote -v
      echo "HEAD: $(git -C "$root" rev-parse HEAD 2>/dev/null)"
      echo "branch: $(git -C "$root" branch --show-current)"
      echo "--- status"
      git -C "$root" status --porcelain
    } >"$udir/meta/git.txt" 2>&1
  fi
}

# redis_bgsave <container>: makes Redis write a fresh dump.rdb and waits for it.
redis_bgsave() {
  local c=$1 before after i
  local cli='${REDIS_PASSWORD:+env REDISCLI_AUTH="$REDIS_PASSWORD"} redis-cli'
  before=$(docker exec "$c" sh -c "$cli LASTSAVE") || { fail "redis $c: LASTSAVE failed"; return; }
  docker exec "$c" sh -c "$cli BGSAVE" >/dev/null || { fail "redis $c: BGSAVE failed"; return; }
  for ((i = 0; i < 120; i++)); do
    after=$(docker exec "$c" sh -c "$cli LASTSAVE" || true)
    [[ $after != "$before" ]] && break
    sleep 1
  done
  if [[ $after == "$before" ]] ||
     ! docker exec "$c" sh -c "$cli INFO persistence" | grep -q 'rdb_last_bgsave_status:ok'; then
    fail "redis $c: BGSAVE did not finish"
  else
    log "  redis $c: dump.rdb saved"
  fi
}

# pg_dump_all <container> <unit dir>: plain SQL (restic compresses and dedups it).
pg_dump_all() {
  local c=$1 udir=$2 out="$2/db/$1.pg_dumpall.sql"
  mkdir -p "$udir/db"
  if docker exec "$c" sh -c 'pg_dumpall -U "${POSTGRES_USER:-postgres}"' >"$out"; then
    log "  postgres $c: $(du -h "$out" | cut -f1)"
  else
    fail "postgres $c: pg_dumpall failed"
  fi
}

# snapshot_mount <type> <source> <dest dir>: copies a volume or bind dir via the helper.
snapshot_mount() {
  local type=$1 src=$2 dst=$3 out rc=0
  mkdir -p "$dst"
  out=$(docker run --rm --network none --log-driver none \
          -v "$src:/src" -v "$dst:/dst" \
          -e EXCLUDES="${MOUNT_EXCLUDES[$src]:-}" -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
          "$HELPER_IMAGE" 2>&1) || rc=$?
  [[ -n $out ]] && sed 's/^/    /' <<<"$out"
  ((rc == 0)) || fail "$type $src: snapshot failed (code $rc)"
}

# collect_container <container id> <unit dir>
collect_container() {
  local id=$1 udir=$2 json name image mounts type src dest rw
  json=$(docker inspect "$id") || { fail "inspect $id failed"; return; }
  name=$(jq -r '.[0].Name | ltrimstr("/")' <<<"$json")
  image=$(jq -r '.[0].Config.Image' <<<"$json")
  mkdir -p "$udir/meta"
  jq '.[0]' <<<"$json" >"$udir/meta/$name.inspect.json"

  local running is_pg=0 is_redis=0
  running=$(jq -r '.[0].State.Running' <<<"$json")
  [[ $image =~ (^|/)postgres(:|$) ]] && is_pg=1
  [[ $image =~ (^|/)redis(:|$) ]] && is_redis=1

  if ((is_pg)); then
    if [[ $running == true ]]; then pg_dump_all "$name" "$udir"; else fail "postgres $name is not running, no dump"; fi
  fi
  if ((is_redis)) && [[ $running == true ]]; then redis_bgsave "$name"; fi

  while IFS=$'\t' read -r type src dest rw; do
    [[ $type == volume || $type == bind ]] || continue
    # Postgres data files are useless while the server runs; the dump covers them.
    if ((is_pg)) && [[ $dest == /var/lib/postgresql/data ]]; then continue; fi
    [[ -n ${SEEN_MOUNTS[$src]:-} ]] && continue
    SEEN_MOUNTS[$src]=1

    if [[ $type == bind && -f $src ]]; then
      copy_host_path "$src" "$udir/config/fs"
      log "  bind file $src"
    elif [[ $type == bind && ! -d $src ]]; then
      fail "bind $src ($name) does not exist"
    else
      log "  $type $src -> $dest ($name)"
      snapshot_mount "$type" "$src" "$udir/data/$name/$(sanitize "$dest")"
      # Where each copy came from, for restore.sh docker-data and the home excludes.
      printf '%s\t%s\t%s\t%s\t%s\n' "$type" "$src" "${udir#"$STAGING"/}/data/$name/$(sanitize "$dest")" \
        "$name" "$dest" >>"$STAGING/_host/meta/mounts.tsv"
      if [[ $type == volume ]]; then
        docker volume inspect "$src" >"$udir/meta/volume.$src.json" || fail "volume inspect $src failed"
      fi
    fi
  done < <(jq -r '.[0].Mounts[] | [.Type, (if .Type == "volume" then .Name else .Source end), .Destination, (.RW | tostring)] | @tsv' <<<"$json")
}

collect_global() {
  local g="$STAGING/_host" p
  mkdir -p "$g/meta"
  crontab -l >"$g/meta/crontab.txt" 2>&1 || true
  docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' >"$g/meta/docker-ps.txt"
  docker image ls --digests --format '{{.Repository}}:{{.Tag}}\t{{.Digest}}\t{{.ID}}' >"$g/meta/images.txt"
  docker volume ls --format '{{.Name}}' >"$g/meta/volumes.txt"
  # Compose recreates its own networks; this is for reference (subnets, who is attached).
  docker network ls -q | xargs -r docker network inspect >"$g/meta/networks.json"
  systemctl --user list-timers --all --no-pager >"$g/meta/user-timers.txt" 2>&1 || true
  for p in "${EXTRA_PATHS[@]}"; do copy_host_path "$p" "$g/fs"; done
}
