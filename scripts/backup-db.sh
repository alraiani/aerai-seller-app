#!/usr/bin/env bash
# Exports the live Azure SQL database (AERaiSeller) to a BACPAC file on this machine: an off-Azure
# copy for redundancy and the source for a local copy to test queries against real data
# (scripts/restore-local-db.sh). Free: SqlPackage runs here, so nothing is written to an Azure
# storage account. Read-only against the database. It does not call Amazon or the web app.
#
# Signs in to the database as you through the Azure CLI (Entra-only server; you must be in the
# "AERai SQL Admins" group). No token or password is ever printed or written to a file.
#
# Firewall: the resource group has a CanNotDelete lock, so no temporary rule is added and removed.
# A permanent rule named backup-<your user> is created once and updated in place when your public
# IP changes.
#
# Keeps the newest 14 exports plus the first export of each month for 12 months, in the backup
# folder and in the optional mirror folder.
#
# A live export is not transactionally consistent (rows written during the export may be partly in
# it). Run it at a quiet hour; the launchd job (scripts/install-backup-schedule.sh) runs it at 02:30.
#
# Requires: az (logged in), SqlPackage (dotnet tool install -g microsoft.sqlpackage).
#
# Usage:  scripts/backup-db.sh
# Settings (environment variables, all optional):
#   AERAI_SQL_SERVER       logical server name     default: sql-aerai-seller-prod
#   AERAI_SQL_RG           resource group          default: rg-aerai-seller-prod
#   AERAI_SQL_DATABASE     database                default: AERaiSeller
#   AERAI_BACKUP_DIR       where exports go        default: ~/AERaiBackups
#   AERAI_BACKUP_MIRROR    second copy (external drive, private cloud folder); unset = none
#   AERAI_BACKUP_RESTORE   1 = also load the new export into local Docker (restore-local-db.sh)

set -euo pipefail

# launchd starts jobs with a bare PATH; add where az, dotnet tools, and docker usually live.
export PATH="$HOME/.dotnet/tools:/opt/homebrew/bin:/usr/local/bin:/usr/local/share/dotnet:$PATH"

script_dir="$(cd "$(dirname "$0")" && pwd)"
server="${AERAI_SQL_SERVER:-sql-aerai-seller-prod}"
resource_group="${AERAI_SQL_RG:-rg-aerai-seller-prod}"
database="${AERAI_SQL_DATABASE:-AERaiSeller}"
backup_dir="${AERAI_BACKUP_DIR:-$HOME/AERaiBackups}"
mirror_dir="${AERAI_BACKUP_MIRROR:-}"
rule_name="backup-$(id -un)"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

notify_failure() {
  local status=$?
  log "Backup FAILED (exit $status)."
  # Best effort: a macOS notification, so a failing nightly job doesn't go unnoticed.
  osascript -e 'display notification "The nightly database export failed. See ~/AERaiBackups/backup.log." with title "AERai backup"' >/dev/null 2>&1 || true
  exit "$status"
}
trap notify_failure ERR

for tool in az sqlpackage curl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    log "$tool is not installed or not on PATH." >&2
    [[ "$tool" == sqlpackage ]] && log "Install it with: dotnet tool install -g microsoft.sqlpackage" >&2
    false
  fi
done

if ! sqlpackage /version >/dev/null 2>&1; then
  log "SqlPackage does not start. If it says a newer .NET is needed, install a version that matches yours, e.g. dotnet tool update -g microsoft.sqlpackage --version 170.5.96 --allow-downgrade" >&2
  false
fi

if ! az account show -o none 2>/dev/null; then
  log "The Azure CLI is not signed in. Run: az login" >&2
  false
fi

mkdir -p "$backup_dir"

# Only one export at a time (a slow manual run and the nightly job must not overlap).
lock_dir="$backup_dir/.backup.lock"
if ! mkdir "$lock_dir" 2>/dev/null; then
  log "Another backup is running (or a stale lock was left at $lock_dir; remove it if no backup is running)." >&2
  exit 1
fi
cleanup() { rm -rf "$lock_dir"; rm -f "${partial:-}"; }
trap cleanup EXIT

# --- Firewall: make the permanent rule match this machine's public IP ------------------------------
public_ip="$(curl -fsS --max-time 15 https://api.ipify.org)"
if [[ ! "$public_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  log "Could not work out this machine's public IPv4 address." >&2
  false
fi
current_rule_ip="$(az sql server firewall-rule show -g "$resource_group" -s "$server" -n "$rule_name" \
  --query startIpAddress -o tsv 2>/dev/null || true)"
if [[ "$current_rule_ip" != "$public_ip" ]]; then
  # create is create-or-update; it never deletes, so the resource group's lock doesn't block it.
  log "Setting firewall rule $rule_name to $public_ip (was ${current_rule_ip:-none})."
  az sql server firewall-rule create -g "$resource_group" -s "$server" -n "$rule_name" \
    --start-ip-address "$public_ip" --end-ip-address "$public_ip" -o none
  # Azure takes a moment to apply a new rule.
  sleep 30
fi

# --- Export ------------------------------------------------------------------------------------------
stamp="$(date '+%Y%m%d-%H%M')"
file="$backup_dir/$database-$stamp.bacpac"
# SqlPackage requires the .bacpac extension; the hidden in-progress name keeps a half-written
# export from ever looking like a good one (pruning and restore only match the final names).
partial="$backup_dir/.inprogress-$database-$stamp.bacpac"

# "Active Directory Default" signs in with the Azure CLI's login, so no token passes through this
# script or appears on a command line.
connection="Server=tcp:$server.database.windows.net,1433;Database=$database;Authentication=Active Directory Default;Encrypt=True;Connect Timeout=60"

log "Exporting $database from $server to $file"
started=$SECONDS
sqlpackage /Action:Export \
  /SourceConnectionString:"$connection" \
  /TargetFile:"$partial" \
  /p:CommandTimeout=600 \
  /Quiet:True >/dev/null

if [[ ! -s "$partial" ]]; then
  log "The export finished but the file is empty." >&2
  false
fi
mv "$partial" "$file"
size="$(du -h "$file" | cut -f1 | tr -d ' ')"
log "Exported $size in $((SECONDS - started)) s."

# --- Retention ---------------------------------------------------------------------------------------
# Keep the newest 14, plus the oldest export of each of the last 12 months. bash 3.2 (macOS) has
# no associative arrays, so months already kept are tracked in a plain string.
prune() {
  local dir="$1"
  local files=() kept_months=" " cutoff name month keep i count
  while IFS= read -r name; do files+=("$name"); done < <(ls -1 "$dir" 2>/dev/null | grep -E "^$database-[0-9]{8}-[0-9]{4}\.bacpac$" | sort)
  count=${#files[@]}
  (( count == 0 )) && return 0
  cutoff="$(date -v-11m '+%Y%m')"
  for (( i = 0; i < count; i++ )); do
    name="${files[$i]}"
    month="${name:${#database}+1:6}"
    keep=0
    (( i >= count - 14 )) && keep=1
    if [[ "$month" > "$cutoff" || "$month" == "$cutoff" ]] && [[ "$kept_months" != *" $month "* ]]; then
      keep=1
      kept_months="$kept_months$month "
    fi
    if (( keep == 0 )); then
      rm -f "$dir/$name"
      log "Pruned $dir/$name"
    fi
  done
}
prune "$backup_dir"

if [[ -n "$mirror_dir" ]]; then
  if mkdir -p "$mirror_dir" 2>/dev/null && cp "$file" "$mirror_dir/"; then
    log "Copied to $mirror_dir"
    prune "$mirror_dir"
  else
    # The local export is still good; report the mirror without failing the whole run.
    log "WARNING: could not copy to the mirror folder $mirror_dir (drive not connected?)." >&2
    osascript -e 'display notification "The export worked but the mirror copy failed." with title "AERai backup"' >/dev/null 2>&1 || true
  fi
fi

if [[ "${AERAI_BACKUP_RESTORE:-0}" == "1" ]]; then
  if "$script_dir/restore-local-db.sh" "$file"; then
    log "Local copy refreshed."
  else
    log "WARNING: the export worked but refreshing the local copy failed (is Docker running?)." >&2
  fi
fi

log "Backup done: $file"
