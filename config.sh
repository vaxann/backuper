# Backuper settings. Sourced by backup.sh, restore.sh and install.sh.

# restic repository on the Synology NAS, over SFTP (ssh alias from ~/.ssh/config).
# Synology's SFTP root is the list of shares, so /backup is /volume1/backup.
export RESTIC_REPOSITORY="sftp:synology-serbia:/backup/dev-server-docker"
export RESTIC_PASSWORD_FILE="$HOME/.config/backuper/restic-password"
RESTIC_HOST="dev-server"

# Local working dirs. The staging path stays the same on every run, so restic
# finds the previous snapshot as a parent.
STATE_DIR="$HOME/.cache/backuper"
STAGING="$STATE_DIR/staging"
# Free space needed on the staging filesystem before collecting (staging is ~2G).
MIN_FREE_GB=10

# Helper image (alpine + sqlite + tar) that reads volumes; built from helper/.
HELPER_IMAGE="backuper-helper:local"

# Compose projects that are not backed up (torrentlasso dev env: mongo, redis-dev).
SKIP_PROJECTS=(local)

# Compose working dirs (globs) that are not backed up: throwaway stacks that
# agent jobs start under ~/.claude.
SKIP_WORKDIRS=("$HOME/.claude/*")

# Paths inside a volume or bind mount that are not copied. The key is the volume
# name or the absolute bind source; the value is a space-separated list of paths
# relative to the mount root. Caches, rebuildable indexes, git clones, Redis AOF
# (dump.rdb is taken instead).
declare -A MOUNT_EXCLUDES=(
  [kb-index]="bleve repos"
  [words-learner_words-data]="tts-cache"
  [vpn-zerotier_redis-data]="appendonlydir"
)

# Extra host paths copied into every backup.
EXTRA_PATHS=(
  "$HOME/.config/knowledge-base-mcp"
)

# --- Home snapshot (tag "home") ---------------------------------------------------
# The whole home dir goes into a second snapshot every night: project dirs with
# their .git (unpushed commits, stashes, untracked files), Claude Code sessions
# (~/.claude, ~/.claude.json), herdr sessions and worktrees, dotfiles, ~/.ssh.
# Restored in place, it gives back the same tree at the same paths.
HOME_BACKUP=1
# Not backed up: caches, toolchains and editor servers (reinstallable), build
# output and dependencies (rebuildable), bulk test data. restic patterns: an
# absolute path matches that path, a bare name matches it at any depth. Dirs with
# a CACHEDIR.TAG (cargo target/, etc.) are skipped too. Bind-mounted data dirs of
# containers are added at run time: their consistent copy is in the docker snapshot.
HOME_EXCLUDES=(
  "$HOME/.cache" "$HOME/.npm" "$HOME/.nvm" "$HOME/.rustup" "$HOME/.cargo/registry" "$HOME/.cargo/git"
  "$HOME/go/pkg" "$HOME/.cursor-server" "$HOME/.vscode-server" "$HOME/.vscode-server-insiders"
  "$HOME/.zed_server" "$HOME/.espressif" "$HOME/.platformio" "$HOME/esp"
  "$HOME/.local/share/claude" "$HOME/.local/share/zed" "$HOME/.local/share/Trash"
  "$HOME/.local/share/zig-*" "$HOME/.local/share/nvim/lazy" "$HOME/.local/share/nvim/mason"
  "$HOME/.local/share/empryo/lazy" "$HOME/.local/share/empryo/mason"
  "$HOME/.claude-empty-*" "$HOME/.claude.json.tmp.*" "$HOME/.claude/debug" "$HOME/.claude/telemetry"
  "$HOME/.config/herdr/*.sock" "$HOME/.config/herdr/*.log"
  "$HOME/cloudflared.deb"
  # Scratch dir of restore.sh.
  "$HOME/backuper-restore"
  # Downloaded movies used as test data for the torrentlasso edge.
  "$HOME/pet-projects/torrentlasso-pwa/edge/data"
  # torrentlasso dev env (skipped above) and its old root-owned transmission config.
  "$HOME/pet-projects/torrentlasso/environment/local" "$HOME/pet-projects/torrentlasso/environment/transmission"
  node_modules .venv venv __pycache__ .next .turbo .gradle .pio managed_components .pytest_cache .mypy_cache
)

# System files copied as root into the docker snapshot (_host/system/system.tar),
# plus package lists. Needs passwordless sudo; skipped with a warning without it.
# /var/lib/zerotier-one: the node identity (same ZeroTier address, authorization and IP).
SYSTEM_PATHS=(/etc /usr/local /opt /root /var/spool/cron /var/lib/zerotier-one)

# Directories skipped while looking for .env files in a project repo.
ENV_SEARCH_PRUNE=(node_modules .git .claude vendor dist build .venv venv target .next)
ENV_SEARCH_DEPTH=4

# Retention.
KEEP_DAILY=7
KEEP_WEEKLY=4
KEEP_MONTHLY=6

# Integrity check: day of week (1 = Monday ... 7 = Sunday) and share of pack
# data read back from the NAS.
CHECK_WEEKDAY=7
CHECK_READ_SUBSET="5%"

# PCIe / NVMe monitor (monitor/pcie-monitor.sh): the system SSD and its link.
PCIE_DEVICE="0000:01:00.0"
NVME_CTRL="nvme0"
# Baseline in Dec 2026 is ~900 corrected errors/hour.
PCIE_COR_ALERT_PER_HOUR=3000
PCIE_ALERT_COOLDOWN_H=6
PCIE_REPORT_HOUR=9
PCIE_DAILY_REPORT=1

# Notifications through notificator (notificator-native on this host).
NOTIFY_URL="http://127.0.0.1:54210"
NOTIFY_TOKEN_FILE="$HOME/.config/backuper/notificator-token"
NOTIFY_ON_SUCCESS=1
