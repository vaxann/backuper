# backuper

Nightly backup of `dev-server` to the Synology NAS (`synology-serbia`) as an
encrypted restic repository over SFTP. Goal: a new server restored from it looks
exactly like this one: same paths, repos with their local commits and
uncommitted work, Claude Code and herdr sessions, container data.

- Repo: `sftp:synology-serbia:/backup/dev-server-docker` (= `/volume1/backup/dev-server-docker`)
- Password: `~/.config/backuper/restic-password`. **Keep a copy outside this server**:
  without it the backups cannot be decrypted.
- Schedule: systemd user timer `backuper.timer`, 04:00 Europe/Belgrade, `Persistent=true`.
- Retention: 7 daily, 4 weekly, 6 monthly. On Sundays `restic check` reads back 5% of the data.
- Notifications: notificator (`~/.config/backuper/notificator-token`). Errors are sent
  with high priority, success with low priority and a short summary.

## What is backed up

Each run makes two snapshots:

| Tag | Path | What |
|---|---|---|
| `nightly` | `~/.cache/backuper/staging` | Docker: compose files, `.env`, bind-mounted configs, consistent copies of volumes and bind dirs, Postgres dumps; machine manifests and system files (`_host/`) |
| `home` | `$HOME` | everything in the home dir except `HOME_EXCLUDES` (see below) |

### Docker (`nightly`)

Every container from `docker ps -a` is grouped by its compose working dir
(`com.docker.compose.project.working_dir`), so new projects are picked up without
editing anything. For each one:

| Where in the snapshot | What |
|---|---|
| `<unit>/config/fs/<abs path>` | compose files, every `.env*` in the project's git repo (depth 4), bind-mounted files |
| `<unit>/data/<container>/<mount>/` | contents of volumes and bind-mounted dirs |
| `<unit>/db/<container>.pg_dumpall.sql` | `pg_dumpall` of Postgres containers (their data dir is not copied) |
| `<unit>/meta/` | `docker inspect` of each container and volume, git remote / HEAD / status |
| `_host/meta/` | crontab, `docker ps`, image digests, volume list, `networks.json` (docker networks with subnets), `mounts.tsv` (where each data copy came from) |
| `_host/workspace/` | `repos.tsv`: every git repo under `$HOME` with branch, HEAD, upstream, local-only commits, changed / untracked files, stashes, origin; `branches.tsv` |
| `_host/system/` | `system.tar` (`/etc`, `/usr/local`, `/opt`, `/root`, cron spool, ZeroTier identity `/var/lib/zerotier-one`, taken as root), dpkg / apt / snap package lists, enabled units, OS / docker versions |
| `_host/fs/` | `EXTRA_PATHS` |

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

### Home (`home`)

The whole home dir, so it comes back at the same paths:

- every project dir **with its `.git`**: local branches and commits that are on no
  remote, stashes, uncommitted and untracked files, ignored files like `.env`;
  git worktrees (`~/.herdr/worktrees`, `.claude/worktrees`);
- Claude Code: `~/.claude` (session transcripts in `projects/`, `history.jsonl`,
  `file-history`, jobs, skills, plugins, settings, memory, credentials) and `~/.claude.json`;
- herdr: `~/.config/herdr` (`session.json` with spaces, tabs, panes and the Claude
  session id of each pane), `~/.local/state/herdr`, `~/.herdr/worktrees`;
- dotfiles, `~/.ssh`, `~/.config` (incl. systemd user units, backuper secrets), `~/.local/bin`.

Not included (`HOME_EXCLUDES`): caches and package stores (`.cache`, `.npm`, `go/pkg`,
cargo registry), toolchains and editor servers (`.nvm`, `.rustup`, `.espressif`,
`.platformio`, `~/esp`, `.vscode-server*`, `.cursor-server`, `.zed_server`, Claude
Code binaries in `.local/share/claude`), dependencies and build output
(`node_modules`, `.venv`, `.next`, `managed_components`, dirs with `CACHEDIR.TAG`
such as cargo `target/`), torrentlasso test downloads (`edge/data`). Bind-mounted
data dirs of containers are excluded at run time: their consistent copy is in the
docker snapshot and `restore.sh docker-data` puts it back.

## Commands

```sh
./backup.sh --dry-run                     # collect the docker part into staging, no upload
systemctl --user start backuper.service   # run a backup now
journalctl --user -u backuper -n 100      # last run's log
systemctl --user list-timers backuper.timer

./restore.sh snapshots
./restore.sh home [snapshot]              # browse: into ~/backuper-restore/home-<id>
./restore.sh home [snapshot] --in-place   # over $HOME (new server)
./restore.sh docker-data [snapshot]       # all bind dirs and volumes back in place
./restore.sh verify [snapshot]            # repos now vs. repos.tsv of the snapshot
./restore.sh ls [snapshot]                # units in a docker snapshot
./restore.sh fetch <unit> [snapshot] [target]   # one unit, default ~/backuper-restore/<snapshot>
./restore.sh push-volume <dir> <volume>   # one volume (containers stopped)
```

`restic` itself works too: `source config.sh && restic snapshots`.

## Restoring the whole server

Same user (`ivanabramenko`, uid 1000) and home path: Claude Code finds its
sessions by the absolute project path, git worktrees and herdr store absolute paths.

1. Install Ubuntu, create the user, `sudo` for it. Install docker with
   `{"data-root": "/home/docker-data"}` in `/etc/docker/daemon.json`.
2. Put the NAS ssh key into `~/.ssh` and the `synology-serbia` alias into `~/.ssh/config`,
   install restic into `~/.local/bin`, (the NAS is reached over ZeroTier: until step 4 brings the
   old identity back, join the network with a new one and authorize it, or use the NAS's LAN address), put the password into `~/.config/backuper/restic-password`,
   clone this repo into `~/pet-projects/backuper`.
3. `./restore.sh home latest --in-place`: the home dir with all repos (no cloning
   needed, `.git` is in the snapshot), Claude Code and herdr sessions.
4. System: `./restore.sh fetch _host`, then take what is needed from
   `_host/system/system.tar` (`sudo tar -xpf ... -C / usr/local/bin ...`; do not untar
   all of `/etc` over a new install) and install packages from `apt-manual.txt`.
   Networks:
   - ZeroTier: install `zerotier-one`, `sudo systemctl stop zerotier-one`,
     `sudo tar -xpf system.tar -C / var/lib/zerotier-one`, start it again. Same node
     address, so it stays authorized in the network with the same IP.
   - Cloudflare Tunnel: install `cloudflared`, extract `etc/systemd/system/cloudflared.service`
     (the tunnel token is in it), `sudo systemctl daemon-reload && sudo systemctl enable --now cloudflared`.
     `~/.cloudflared` comes back with the home dir.
   - LAN address: `etc/netplan/`. Docker networks are created by `docker compose up`;
     none of them is `external`, `_host/meta/networks.json` is for reference.
5. Toolchains back: nvm / node, rustup, go, Claude Code (`curl -fsSL https://claude.ai/install.sh | bash`),
   then `npm install` / builds in the projects you use.
6. `./restore.sh docker-data latest`: bind dirs and volumes with their owners.
7. Start the projects: `docker compose up -d` in each working dir from `_host/meta/docker-ps.txt` /
   `<unit>/meta/*.inspect.json`. For Postgres start the db service first and load the dump
   (the command is printed by `docker-data`).
8. `crontab _host/meta/crontab.txt`; `./install.sh` (timers);
   `systemctl --user enable --now` the other units from `_host/system/user-units-enabled.txt`.
9. `./restore.sh verify`: every repo has the same HEAD, branch, changed and untracked
   files and stashes as in the snapshot. Repos marked "not in home snapshot" (e.g.
   `~/esp/esp-idf`) are cloned from the URL and commit it prints.

Restoring one project on this server: `./restore.sh fetch <unit>`, copy
`config/fs/...` back, `docker compose down`, `push-volume` / copy bind dirs,
load the db dump, `docker compose up -d`.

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
