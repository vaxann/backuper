#!/bin/sh
# Runs inside the helper container: copies /src to /dst.
# SQLite databases are copied with the online backup API (a consistent
# snapshot while the app keeps writing), everything else with tar.
# Original owners go to /dst/.backuper-owners ("uid:gid ./path" per line).
# Env: EXCLUDES (paths relative to /src), HOST_UID, HOST_GID.
set -eu

# Whatever happens, leave /dst owned by the backup user: root-owned leftovers
# would stop the next run from cleaning the staging dir.
trap 'chown -R "${HOST_UID}:${HOST_GID}" /dst' EXIT

cd /src
list=/tmp/exclude.list
dbs=/tmp/sqlite.list
: >"$list"
: >"$dbs"

prune=""
for p in ${EXCLUDES:-}; do
  echo "./$p" >>"$list"
  prune="$prune -path ./$p -prune -o"
done

# shellcheck disable=SC2086
find . $prune -type f -size +0 -print | while IFS= read -r f; do
  case "$f" in *-wal|*-shm|*-journal) continue ;; esac
  if [ "$(head -c 15 "$f" 2>/dev/null)" = "SQLite format 3" ]; then
    echo "$f" >>"$dbs"
    printf '%s\n%s-wal\n%s-shm\n%s-journal\n' "$f" "$f" "$f" "$f" >>"$list"
  fi
done

# Exit code 1 means "file changed as we read it": fine for logs and caches.
rc=0
tar -C /src --anchored --no-wildcards --exclude-from="$list" -cf - . 2>/tmp/tar.err \
  | tar -C /dst -xf - 2>>/tmp/tar.err || rc=$?
if [ "$rc" -gt 1 ]; then
  # One line per file, can be thousands (e.g. a full disk): show the start only.
  head -n 20 /tmp/tar.err >&2
  echo "tar failed with code $rc ($(wc -l </tmp/tar.err) errors)" >&2
  exit 1
fi

fail=0
while IFS= read -r f; do
  owner=$(stat -c %u:%g "$f")
  out="/tmp/sqlite-backup.db"
  rm -f "$out"
  # Run as the file owner, so a -shm file sqlite may create keeps the app's owner.
  if [ "${owner%%:*}" = 0 ]; then
    sqlite3 -cmd ".timeout 30000" "$f" ".backup '$out'" || { echo "sqlite backup failed: $f" >&2; fail=1; continue; }
  else
    setpriv --reuid="${owner%%:*}" --regid="${owner##*:}" --clear-groups \
      sqlite3 -cmd ".timeout 30000" "$f" ".backup '$out'" || { echo "sqlite backup failed: $f" >&2; fail=1; continue; }
  fi
  check=$(sqlite3 "$out" "PRAGMA quick_check;" 2>&1 || true)
  if [ "$check" != "ok" ]; then
    echo "sqlite quick_check failed: $f: $check" >&2
    fail=1
    continue
  fi
  mkdir -p "/dst/$(dirname "$f")"
  mv "$out" "/dst/$f"
  echo "sqlite: $f"
done <"$dbs"

# The backup user must be able to read everything, so files are chowned to it;
# the original owners are kept in a manifest that restore.sh applies.
(cd /dst && find . -exec stat -c '%u:%g %n' {} + >/tmp/owners)
mv /tmp/owners /dst/.backuper-owners
exit "$fail"
