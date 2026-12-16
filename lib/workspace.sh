# Home snapshot and the manifests that describe the machine: git repos, system
# files, packages. Sourced by backup.sh and restore.sh.

# Dirs not searched for git repos: caches, toolchains, editor plugin clones.
# Absolute paths match that path, bare names match at any depth.
REPO_SEARCH_PRUNE=("$HOME/.cache" "$HOME/.npm" "$HOME/.nvm" "$HOME/.rustup" "$HOME/.cargo" "$HOME/.cursor-server"
  "$HOME/.vscode-server" "$HOME/.vscode-server-insiders" "$HOME/.zed_server" "$HOME/.espressif"
  "$HOME/.platformio" "$HOME/.local" "$HOME/go" node_modules managed_components .venv venv)

# is_home_excluded <abs path>: true if an absolute HOME_EXCLUDES entry covers it.
is_home_excluded() {
  local p=$1 e
  for e in "${HOME_EXCLUDES[@]}"; do
    [[ $e == /* ]] || continue
    # shellcheck disable=SC2053
    [[ $p == $e || $p == $e/* ]] && return 0
  done
  return 1
}

# collect_repos <out dir>: one line per git repo or worktree under $HOME.
# Columns: path, branch, HEAD, upstream, ahead, behind, commits on local branches
# that no remote has, changed files, untracked files, stashes, in home snapshot
# (yes/no), origin URL.
collect_repos() {
  local out=$1 dir branch head up ahead behind local_only changed untracked stashes inb url
  local -a prune=()
  for dir in "${REPO_SEARCH_PRUNE[@]}"; do
    if [[ $dir == /* ]]; then prune+=(-path "$dir" -o); else prune+=(-name "$dir" -o); fi
  done
  mkdir -p "$out"
  printf '# path\tbranch\thead\tupstream\tahead\tbehind\tlocal_only\tchanged\tuntracked\tstashes\tin_home_snapshot\torigin\n' >"$out/repos.tsv"
  while IFS= read -r -d '' dir; do
    dir=${dir%/.git}
    # Submodules come back with their parent repo (git submodule update).
    [[ -n $(git -C "$dir" rev-parse --show-superproject-working-tree 2>/dev/null) ]] && continue
    branch=$(git -C "$dir" branch --show-current 2>/dev/null)
    head=$(git -C "$dir" rev-parse -q --verify HEAD 2>/dev/null || echo none)
    up=$(git -C "$dir" rev-parse --abbrev-ref '@{upstream}' 2>/dev/null || true)
    ahead="" behind=""
    if [[ -n $up ]]; then
      read -r ahead behind < <(git -C "$dir" rev-list --left-right --count "HEAD...$up" 2>/dev/null || echo "? ?")
    fi
    local_only=$(git -C "$dir" rev-list --count --branches --not --remotes 2>/dev/null || echo "?")
    changed=$(git -C "$dir" status --porcelain --untracked-files=no 2>/dev/null | wc -l)
    untracked=$(git -C "$dir" ls-files --others --exclude-standard 2>/dev/null | wc -l)
    stashes=$(git -C "$dir" stash list 2>/dev/null | wc -l)
    url=$(git -C "$dir" remote get-url origin 2>/dev/null || true)
    if is_home_excluded "$dir"; then inb=no; else inb=yes; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$dir" "${branch:-(detached)}" "$head" "$up" \
      "$ahead" "$behind" "$local_only" "$changed" "$untracked" "$stashes" "$inb" "$url" >>"$out/repos.tsv"
    # Local branches with what is not on any remote: lost if the home snapshot is lost.
    git -C "$dir" for-each-ref --format='%(refname:short)%09%(objectname:short)%09%(upstream:short)%09%(upstream:track)' \
      refs/heads 2>/dev/null | sed "s|^|$dir\t|" >>"$out/branches.tsv"
  done < <(find "$HOME" -xdev -type d \( "${prune[@]}" -false \) -prune -o -name .git -print0 2>/dev/null | sort -z)
  log "  $(($(wc -l <"$out/repos.tsv") - 1)) git repos"
}

# collect_system <out dir>: system config as root (one tar keeps owners and
# modes) and the package lists needed to rebuild the machine.
collect_system() {
  local out=$1 p
  local -a paths=()
  mkdir -p "$out"
  for p in "${SYSTEM_PATHS[@]}"; do [[ -e $p ]] && paths+=("${p#/}"); done
  if sudo -n true 2>/dev/null; then
    sudo -n tar -C / --one-file-system -cpf - "${paths[@]}" 2>"$out/system.tar.err" >"$out/system.tar" ||
      [[ $? == 1 ]] || fail "system tar failed: $(head -n 3 "$out/system.tar.err")"
    log "  system files: $(du -h "$out/system.tar" | cut -f1)"
  else
    warn "no passwordless sudo: system files (${SYSTEM_PATHS[*]}) not saved"
  fi
  dpkg --get-selections >"$out/dpkg-selections.txt" 2>/dev/null || true
  apt-mark showmanual >"$out/apt-manual.txt" 2>/dev/null || true
  snap list >"$out/snap-list.txt" 2>/dev/null || true
  {
    echo "hostname: $(hostname)"
    echo "user: $(id)"
    echo "kernel: $(uname -r)"
    grep PRETTY_NAME /etc/os-release
    echo "docker: $(docker version --format '{{.Server.Version}}' 2>/dev/null)"
    echo "docker root: $(docker info --format '{{.DockerRootDir}}' 2>/dev/null)"
    echo "restic: $(restic version)"
  } >"$out/machine.txt" 2>&1
  systemctl list-unit-files --state=enabled --no-pager >"$out/system-units-enabled.txt" 2>&1 || true
  systemctl --user list-unit-files --state=enabled --no-pager >"$out/user-units-enabled.txt" 2>&1 || true
}

# backup_home: the second snapshot. Sets HOME_SNAP and HOME_ADDED on success.
# Runs in the main shell (not $(...)), so fail/warn reach the run summary.
backup_home() {
  local excl="$STATE_DIR/home-excludes.txt" out="$STATE_DIR/home-backup.json" err="$STATE_DIR/home-backup.err"
  local rc=0 e n summary
  {
    printf '%s\n' "${HOME_EXCLUDES[@]}"
    # Bind-mounted data dirs: their consistent copy is in the docker snapshot.
    awk -F'\t' '$1 == "bind" { print $2 }' "$STAGING/_host/meta/mounts.tsv" 2>/dev/null
  } >"$excl"
  restic backup --host "$RESTIC_HOST" --tag home --json --quiet --one-file-system --exclude-caches \
    --exclude-file "$excl" "$HOME" >"$out" 2>"$err" || rc=$?
  # 3: snapshot written, but some files could not be read.
  if ((rc != 0 && rc != 3)); then
    fail "restic backup of $HOME failed (code $rc): $(tail -n 3 "$err")"
    return 1
  fi
  if ((rc == 3)); then
    n=$(grep -c '"message_type":"error"' "$out" "$err" | awk -F: '{s+=$2} END {print s+0}')
    e=$(cat "$out" "$err" | jq -r 'select(.message_type? == "error") | .item // .error.message' 2>/dev/null | head -n 5)
    warn "home snapshot: $n files could not be read, e.g. $(tr '\n' ' ' <<<"$e")"
  fi
  summary=$(grep '"message_type":"summary"' "$out" | tail -n1)
  HOME_SNAP=$(jq -r '.snapshot_id[0:8]' <<<"$summary")
  HOME_ADDED=$(jq -r '.data_added_packed // .data_added' <<<"$summary" | numfmt --to=iec)
}
