#!/usr/bin/env bash
# Hourly health check of the NVMe system disk and its PCIe link.
#
# Reads the kernel's AER counters for the SSD from sysfs (counted since boot),
# compares them with the previous run and alerts through notificator:
#   - critical: the disk is gone or not "live", or non-fatal/fatal PCIe errors appeared
#   - high:     corrected errors per hour above PCIE_COR_ALERT_PER_HOUR (once per
#               PCIE_ALERT_COOLDOWN_H), SMART critical warning or media errors
#   - low:      daily report after PCIE_REPORT_HOUR local time
#
#   pcie-monitor.sh           normal run (systemd timer)
#   pcie-monitor.sh --report  print the report and send it now
set -euo pipefail

BASE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$BASE/config.sh"
source "$BASE/lib/common.sh"

# Report hour and "today" are local time.
export TZ=Europe/Belgrade

DEV="/sys/bus/pci/devices/$PCIE_DEVICE"
STATE="$STATE_DIR/pcie-monitor.json"
mkdir -p "$STATE_DIR"

now=$(date +%s)
boot_id=$(</proc/sys/kernel/random/boot_id)

counter() { awk -v k="$2" '$1 == k { print $2 }' "$DEV/$1"; }

[[ -f $STATE ]] || echo '{}' >"$STATE"
state=$(<"$STATE")

save() { jq . <<<"$state" >"$STATE.tmp" && mv "$STATE.tmp" "$STATE"; }

# --- disk present and live ------------------------------------------------------
nvme_state=$(cat /sys/class/nvme/"$NVME_CTRL"/state 2>/dev/null || echo missing)
if [[ ! -d $DEV || $nvme_state != live ]]; then
  notify critical "dev-server: NVMe disk problem" \
    "PCIe device \`$PCIE_DEVICE\` present: $([[ -d $DEV ]] && echo yes || echo no), $NVME_CTRL state: \`$nvme_state\`."
  exit 1
fi

cor=$(counter aer_dev_correctable TOTAL_ERR_COR)
nonfatal=$(counter aer_dev_nonfatal TOTAL_ERR_NONFATAL)
fatal=$(counter aer_dev_fatal TOTAL_ERR_FATAL)

# Counters restart from zero on reboot: then the whole value is new. On the very
# first run there is nothing to compare with, so nothing counts as new.
prev_boot=$(jq -r '.boot_id // ""' <<<"$state")
if [[ $prev_boot == "$boot_id" ]]; then
  d_cor=$((cor - $(jq -r '.cor' <<<"$state")))
  d_nonfatal=$((nonfatal - $(jq -r '.nonfatal' <<<"$state")))
  d_fatal=$((fatal - $(jq -r '.fatal' <<<"$state")))
  hours=$(jq -n --argjson a "$now" --argjson b "$(jq -r '.time' <<<"$state")" '(($a - $b) / 3600) | if . < 0.1 then 0.1 else . end')
elif [[ -n $prev_boot ]]; then
  d_cor=$cor d_nonfatal=$nonfatal d_fatal=$fatal
  hours=$(jq -n --argjson up "$(cut -d. -f1 /proc/uptime)" '($up / 3600) | if . < 0.1 then 0.1 else . end')
else
  d_cor=0 d_nonfatal=0 d_fatal=0 hours=1
fi
per_hour=$(jq -n --argjson d "$d_cor" --argjson h "$hours" '$d / $h | floor')

log "corrected +$d_cor (${per_hour}/h), non-fatal +$d_nonfatal, fatal +$d_fatal; since boot: $cor / $nonfatal / $fatal"

# Hourly samples of the last 2 days for the daily report.
state=$(jq --argjson t "$now" --argjson c "$d_cor" --argjson ph "$per_hour" \
  --argjson cut "$((now - 172800))" --arg b "$boot_id" \
  --argjson cor "$cor" --argjson nf "$nonfatal" --argjson f "$fatal" '
  .history = ([(.history // [])[] | select(.t > $cut)] + [{t: $t, cor: $c, per_hour: $ph}])
  | .boot_id = $b | .time = $t | .cor = $cor | .nonfatal = $nf | .fatal = $f' <<<"$state")

# --- alerts ---------------------------------------------------------------------
if ((d_nonfatal > 0 || d_fatal > 0)); then
  notify critical "dev-server: uncorrectable PCIe errors on NVMe" \
    "Non-fatal +$d_nonfatal, fatal +$d_fatal since the last check. The disk may drop out: check \`journalctl -k\` and make sure backups are fresh."
fi

last_alert=$(jq -r '.last_rate_alert // 0' <<<"$state")
if ((per_hour > PCIE_COR_ALERT_PER_HOUR)) && ((now - last_alert > PCIE_ALERT_COOLDOWN_H * 3600)); then
  notify high "dev-server: PCIe errors rising" \
    "NVMe link: $per_hour corrected errors/hour (alert above $PCIE_COR_ALERT_PER_HOUR). Since boot: $cor."
  state=$(jq --argjson t "$now" '.last_rate_alert = $t' <<<"$state")
fi

# --- SMART ----------------------------------------------------------------------
smart_line=""
# smartctl's exit code is a bitmask that is often non-zero on a healthy disk,
# so the JSON itself is checked instead.
smart=$(sudo -n smartctl -j -A -H "/dev/$NVME_CTRL" 2>/dev/null || true)
if jq -e '.nvme_smart_health_information_log.media_errors | numbers' >/dev/null 2>&1 <<<"$smart"; then
  read -r crit media spare used temp passed < <(jq -r '.nvme_smart_health_information_log as $l | [
    $l.critical_warning, $l.media_errors, $l.available_spare, $l.percentage_used,
    (.temperature.current // "?"), (.smart_status.passed // false)] | @tsv' <<<"$smart")
  smart_line="SMART: $([[ $passed == true ]] && echo PASSED || echo FAILED), media errors $media, spare $spare%, wear $used%, ${temp}°C."
  prev_media=$(jq -r '.media_errors // 0' <<<"$state")
  if [[ $passed != true ]] || ((crit != 0)) || ((media > prev_media)); then
    notify high "dev-server: NVMe SMART warning" \
      "Critical warning: $crit, media errors: $media (was $prev_media), health: $passed. Make sure backups are fresh."
  fi
  state=$(jq --argjson m "$media" '.media_errors = $m' <<<"$state")
else
  smart_line="SMART: not available (smartctl via sudo failed)."
fi

# --- daily report ---------------------------------------------------------------
today=$(date +%F)
if [[ ${1:-} == --report ]] ||
   { (($(date +%-H) >= PCIE_REPORT_HOUR)) && [[ $(jq -r '.last_report // ""' <<<"$state") != "$today" ]]; }; then
  read -r day prev_day max_hour < <(jq -r --argjson now "$now" '
    [.history[] | select(.t > $now - 86400) | .cor] as $d
    | [.history[] | select(.t <= $now - 86400) | .cor] as $p
    | [($d | add // 0), ($p | add // 0), ([.history[] | select(.t > $now - 86400) | .per_hour] | max // 0)] | @tsv' <<<"$state")
  body="Corrected PCIe errors in 24h: $day (previous 24h: $prev_day, peak $max_hour/h). Since boot: $cor corrected, $nonfatal non-fatal, $fatal fatal.
$smart_line"
  log "report: $body"
  if ((PCIE_DAILY_REPORT)) || [[ ${1:-} == --report ]]; then
    notify low "dev-server: NVMe / PCIe daily report" "$body"
  fi
  state=$(jq --arg d "$today" '.last_report = $d' <<<"$state")
fi

save
