# Shared helpers: logging, error collection, notifications.

ERRORS=()
WARNINGS=()

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

# Records a failure without stopping the run; the summary reports it.
fail() {
  ERRORS+=("$*")
  log "ERROR: $*" >&2
}

# Something worth knowing that does not make the backup incomplete.
warn() {
  WARNINGS+=("$*")
  log "WARN: $*"
}

# notify <priority> <title> <body>
notify() {
  local priority=$1 title=$2 body=$3 token
  [[ -r $NOTIFY_TOKEN_FILE ]] || { log "notify: no token in $NOTIFY_TOKEN_FILE, skipped"; return 0; }
  token=$(<"$NOTIFY_TOKEN_FILE")
  jq -n --arg t "$title" --arg b "$body" --arg p "$priority" \
    '{title: $t, body: $b, priority: $p, source: "backuper"}' |
    curl -sS -m 20 -o /dev/null -w '%{http_code}' -X POST "$NOTIFY_URL/api/v1/notifications" \
      -H "Authorization: Bearer $token" -H 'Content-Type: application/json' -d @- |
    grep -q '^2' || log "notify: failed to send notification"
}

# Unit name for a compose working dir: path under $HOME with / replaced by _.
unit_name() {
  local dir=${1#"$HOME"/}
  echo "${dir//\//_}"
}

# Turns a mount destination into a single path component.
sanitize() {
  local s=${1#/}
  s=${s//\//_}
  echo "${s:-root}"
}
