#!/usr/bin/env bash
# Installs (or removes) a macOS launchd job that runs scripts/backup-db.sh every night at 02:30
# local time: a quiet hour between the 4-hourly syncs and before the 05:45–07:15 daily ones, so
# the export doesn't compete with them on the small S0 database. If the Mac is asleep at 02:30,
# launchd runs the job once when it wakes. It only runs while you are logged in.
#
# Output goes to $AERAI_BACKUP_DIR/backup.log (default ~/AERaiBackups/backup.log); a failed run also
# shows a macOS notification.
#
# Usage:
#   scripts/install-backup-schedule.sh                 install (or update) the nightly export
#   scripts/install-backup-schedule.sh --with-restore  ... and refresh the local Docker copy afterwards
#   scripts/install-backup-schedule.sh --mirror DIR    ... and copy each export to DIR as well
#   scripts/install-backup-schedule.sh --uninstall     remove the job (backups are kept)
#   launchctl kickstart gui/$(id -u)/com.aerai.db-backup   run it now

set -euo pipefail

label="com.aerai.db-backup"
plist="$HOME/Library/LaunchAgents/$label.plist"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
backup_dir="${AERAI_BACKUP_DIR:-$HOME/AERaiBackups}"
domain="gui/$(id -u)"

restore=0
mirror=""
while (( $# > 0 )); do
  case "$1" in
    --uninstall)
      launchctl bootout "$domain/$label" 2>/dev/null || true
      rm -f "$plist"
      echo "Removed the nightly backup job. Existing backups in $backup_dir were kept."
      exit 0
      ;;
    --with-restore) restore=1 ;;
    --mirror) shift; mirror="${1:?--mirror needs a folder}" ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

# Values go into XML; escape the characters that would break it.
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

mkdir -p "$backup_dir" "$(dirname "$plist")"

mirror_entry=""
if [[ -n "$mirror" ]]; then
  mirror_entry="    <key>AERAI_BACKUP_MIRROR</key><string>$(xml "$mirror")</string>"
fi

cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$(xml "$repo_root/scripts/backup-db.sh")</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Hour</key><integer>2</integer>
    <key>Minute</key><integer>30</integer>
  </dict>
  <key>EnvironmentVariables</key>
  <dict>
    <key>AERAI_BACKUP_DIR</key><string>$(xml "$backup_dir")</string>
    <key>AERAI_BACKUP_RESTORE</key><string>$restore</string>
$mirror_entry
  </dict>
  <key>StandardOutPath</key><string>$(xml "$backup_dir/backup.log")</string>
  <key>StandardErrorPath</key><string>$(xml "$backup_dir/backup.log")</string>
  <key>LowPriorityIO</key><true/>
</dict>
</plist>
EOF

plutil -lint "$plist" >/dev/null

# Reload so an updated plist takes effect.
launchctl bootout "$domain/$label" 2>/dev/null || true
launchctl bootstrap "$domain" "$plist"

echo "Installed $label: nightly at 02:30, log $backup_dir/backup.log"
(( restore == 1 )) && echo "  Also refreshes the local Docker copy (AERaiSeller_Prod) after each export."
[[ -n "$mirror" ]] && echo "  Also copies each export to $mirror"
echo "Run it now with: launchctl kickstart $domain/$label"
