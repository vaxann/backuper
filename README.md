# backuper

Nightly backup of the Docker containers on `dev-server`: compose files, `.env`
files, bind-mounted configs and secrets, volume data and database dumps. Goes to
the Synology NAS (`synology-serbia`) as a restic repository over SFTP, encrypted.

- Repo: `sftp:synology-serbia:/backup/dev-server-docker` (= `/volume1/backup/dev-server-docker`)
- Password: `~/.config/backuper/restic-password`. **Keep a copy outside this server**:
  without it the backups cannot be decrypted.
- Schedule: systemd user timer `backuper.timer`, 04:00 Europe/Belgrade, `Persistent=true`.
- Retention: 7 daily, 4 weekly, 6 monthly. On Sundays `restic check` reads back 5% of the data.
- Notifications: notificator (`~/.config/backuper/notificator-token`). Errors are sent
  with high priority, success with low priority and a short summary.

## What is backed up

Every container from `docker ps -a` is grouped by its compose working dir
(`com.docker.compose.project.working_dir`), so new projects are picked up without
editing anything. For each one:

| Where in the snapshot | What |
|---|---|
| `<unit>/config/fs/<abs path>` | compose files, every `.env*` in the project's git repo (depth 4), bind-mounted files |
| `<unit>/data/<container>/<mount>/` | contents of volumes and bind-mounted dirs |
| `<unit>/db/<container>.pg_dumpall.sql` | `pg_dumpall` of Postgres containers (their data dir is not copied) |
| `<unit>/meta/` | `docker inspect` of each container, git remote / HEAD / status |
| `_host/` | crontab, `docker ps`, image digests, volume list, `EXTRA_PATHS` |

How the data stays consistent without stopping containers:

- **SQLite** (detected by file header): copied with sqlite's online `.backup` and
  checked with `PRAGMA quick_check`. `-wal`/`-shm` files are not copied.
- **Redis**: `BGSAVE`, then `dump.rdb` is copied (AOF is excluded).
- **Postgres**: `pg_dumpall`.
- Everything else: tar.

The copying runs in a throwaway `backuper-helper:local` container (alpine + sqlite,
`--network none`). Files are chowned to the backup user so restic can read them;
original owners are kept in `.backuper-owners` at each mount root.

Skipped (see `config.sh`): compose project `local` (torrentlasso dev env), stacks
under `~/.claude/`, volumes not attached to any container, and the excludes in
`MOUNT_EXCLUDES` (`kb-index/bleve`, `kb-index/repos`, `tts-cache`, Redis `appendonlydir`).

## Commands

```sh
./backup.sh --dry-run                     # collect into ~/.cache/backuper/staging, no upload
systemctl --user start backuper.service   # run a backup now
journalctl --user -u backuper -n 100      # last run's log
systemctl --user list-timers backuper.timer

./restore.sh snapshots
./restore.sh ls [snapshot]                # units in a snapshot
./restore.sh fetch <unit> [snapshot] [target]   # default target ~/backuper-restore/<snapshot>
./restore.sh push-volume <dir> <volume>   # put data back into a volume (containers stopped)
```

`restic` itself works too: `source config.sh && restic snapshots`.

## Restoring a project

1. `./restore.sh fetch pet-projects_chat-mcp` (unit names: `./restore.sh ls`).
2. Configs: copy `config/fs/home/...` back to the same paths, e.g.
   `cp -a ~/backuper-restore/latest/pet-projects_chat-mcp/config/fs$HOME/. ~/`
   (check first what it overwrites). Code comes from git; `meta/git.txt` has the commit.
3. Stop the project: `docker compose down` in its dir (without `-v`).
4. Volumes: `./restore.sh push-volume <unit>/data/<container>/<mount> <volume name>`.
   The volume name is in `meta/<container>.inspect.json` (`.Mounts[].Name`).
   Bind dirs: copy the `data/...` dir back to the bind source and remove `.backuper-owners`.
5. Postgres: start only the db service, then
   `docker exec -i <db container> psql -U <user> -d postgres < db/<container>.pg_dumpall.sql`.
6. `docker compose up -d`.

On a new server: install restic, put the password into `~/.config/backuper/restic-password`,
`source config.sh`, then `restic restore latest --target ~/backuper-restore` and follow the steps above.

## NVMe / PCIe monitor

`monitor/pcie-monitor.sh` runs hourly (`pcie-monitor.timer`). The system SSD logs
thousands of corrected PCIe errors (`RxErr`) per hour; the monitor watches that the
link does not get worse. It reads the kernel's AER counters from
`/sys/bus/pci/devices/<dev>/aer_dev_*` and SMART through `sudo -n smartctl`, keeps
state in `~/.cache/backuper/pcie-monitor.json` and notifies through notificator:

| Priority | When |
|---|---|
| critical | the disk is gone or not `live`; any non-fatal or fatal PCIe error |
| high | corrected errors above `PCIE_COR_ALERT_PER_HOUR` per hour (at most every `PCIE_ALERT_COOLDOWN_H` hours); SMART failed, critical warning or new media errors |
| low | daily report after `PCIE_REPORT_HOUR` (Belgrade time): errors for 24h vs. the previous 24h, SMART summary |

`monitor/pcie-monitor.sh --report` prints and sends the report now.

## Setup

`./install.sh` (idempotent): generates the restic password if missing, builds the
helper image, runs `restic init` if the repo does not exist, installs and enables
the systemd units. Needs restic in `~/.local/bin`, passwordless ssh to
`synology-serbia` and lingering enabled for the user (`loginctl enable-linger`).
