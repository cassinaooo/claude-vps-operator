#!/usr/bin/env bash
# List all Claude Code worker systemd units on the VPS.
set -euo pipefail

HERE="$(dirname "$0")"

"$HERE/ssh-vps.sh" bash <<'REMOTE'
set -euo pipefail

units=$(systemctl --user list-units 'claude-worker-*' --all --no-pager --no-legend --plain 2>/dev/null | awk '{print $1}' || true)

if [[ -z "$units" ]]; then
  echo "No worker services found."
  exit 0
fi

printf "%-35s %-10s %-15s %s\n" "WORKER" "STATE" "UPTIME" "PROJECT_DIR"
printf "%-35s %-10s %-15s %s\n" "------" "-----" "------" "-----------"

for u in $units; do
  state=$(systemctl --user is-active "$u" 2>/dev/null || echo unknown)
  # Extract WorkingDirectory and ActiveEnterTimestamp
  workdir=$(systemctl --user show "$u" -p WorkingDirectory --value 2>/dev/null || echo "?")
  since=$(systemctl --user show "$u" -p ActiveEnterTimestamp --value 2>/dev/null || echo "")
  if [[ -n "$since" && "$state" == "active" ]]; then
    start_epoch=$(date -d "$since" +%s 2>/dev/null || echo "")
    if [[ -n "$start_epoch" ]]; then
      elapsed=$(( $(date +%s) - start_epoch ))
      h=$(( elapsed / 3600 )); m=$(( (elapsed % 3600) / 60 ))
      uptime_human=$(printf "%dh%02dm" "$h" "$m")
    else
      uptime_human="?"
    fi
  else
    uptime_human="-"
  fi
  printf "%-35s %-10s %-15s %s\n" "$u" "$state" "$uptime_human" "$workdir"
done
REMOTE
