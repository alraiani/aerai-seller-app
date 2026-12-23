#!/usr/bin/env bash
# Loads a BACPAC exported by scripts/backup-db.sh into the local Docker SQL Server as its own
# database (AERaiSeller_Prod by default), so queries can be tried against real data without
# touching Azure. The dev database (AERaiSeller) is left alone. The target database is dropped and
# recreated on every run.
#
# The live database's Entra users can't exist outside Azure, so they are removed from a temporary
# copy of the BACPAC first (scripts/bacpac-strip-users.py). The original export is untouched.
# After the import, Amazon sync is paused in the copy (ops.SyncSettings.IsPaused), so pointing the
# local app at it never runs scheduled pulls against it.
#
# Requires: the sql2025 container (docker compose up -d), MSSQL_SA_PASSWORD in .env, SqlPackage,
# python3.
#
# Usage:  scripts/restore-local-db.sh [file.bacpac] [database]
#   file.bacpac  default: the newest export in $AERAI_BACKUP_DIR (default ~/AERaiBackups)
#   database     default: AERaiSeller_Prod

set -euo pipefail

export PATH="$HOME/.dotnet/tools:/opt/homebrew/bin:/usr/local/bin:/usr/local/share/dotnet:$PATH"

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
backup_dir="${AERAI_BACKUP_DIR:-$HOME/AERaiBackups}"
source_file="${1:-}"
database="${2:-AERaiSeller_Prod}"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

if [[ "$database" == "AERaiSeller" ]]; then
  log "Refusing to overwrite the dev database AERaiSeller; pick another name." >&2
  exit 1
fi
if [[ ! "$database" =~ ^[A-Za-z0-9_]+$ ]]; then
  log "Database name may only contain letters, digits, and underscores." >&2
  exit 1
fi

if [[ -z "$source_file" ]]; then
  source_file="$(ls -1t "$backup_dir"/AERaiSeller-*.bacpac 2>/dev/null | head -1 || true)"
  if [[ -z "$source_file" ]]; then
    log "No .bacpac found in $backup_dir. Run scripts/backup-db.sh first." >&2
    exit 1
  fi
fi
[[ -f "$source_file" ]] || { log "File not found: $source_file" >&2; exit 1; }

# The SA password stays in a variable: never echoed, and sqlcmd gets it from its environment.
# First .env (docker compose), else the password in the app's ConnectionStrings:Sql user-secret
# (scripts/set-local-secrets.sh), which is what a container started without compose uses.
sa_password="$(grep -E '^MSSQL_SA_PASSWORD=' "$repo_root/.env" 2>/dev/null | head -1 | cut -d= -f2- || true)"
if [[ -z "$sa_password" ]] && command -v dotnet >/dev/null 2>&1; then
  sa_password="$(dotnet user-secrets --project "$repo_root/src/AERai.Web.UI" list 2>/dev/null | python3 -I -c '
import sys
for line in sys.stdin:
    key, _, value = line.partition(" = ")
    if key.strip() != "ConnectionStrings:Sql":
        continue
    for part in value.strip().split(";"):
        name, _, setting = part.partition("=")
        if name.strip().lower() in ("password", "pwd"):
            print(setting.strip().strip(chr(34)), end="")
' || true)"
fi
if [[ -z "$sa_password" ]]; then
  log "No SA password found: set MSSQL_SA_PASSWORD in $repo_root/.env or ConnectionStrings:Sql in user-secrets." >&2
  exit 1
fi

if ! docker inspect -f '{{.State.Running}}' sql2025 2>/dev/null | grep -q true; then
  log "The sql2025 container is not running. Start it with: docker compose up -d sql2025" >&2
  exit 1
fi

sql() {
  SQLCMDPASSWORD="$sa_password" docker exec -e SQLCMDPASSWORD sql2025 \
    /opt/mssql-tools18/bin/sqlcmd -C -S localhost -U sa -b -h -1 -W "$@"
}

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/aerai-restore.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT
stripped="$work_dir/$(basename "$source_file")"

log "Preparing $source_file (removing Azure-only users from a copy)"
python3 -I "$repo_root/scripts/bacpac-strip-users.py" "$source_file" "$stripped"

log "Dropping $database if it exists"
sql -Q "IF DB_ID(N'$database') IS NOT NULL BEGIN ALTER DATABASE [$database] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$database]; END" >/dev/null

log "Importing into $database (this can take a few minutes; SQL Server runs under emulation)"
started=$SECONDS
# SqlPackage only takes the password on its command line; it is local to this machine and never
# printed.
sqlpackage /Action:Import \
  /SourceFile:"$stripped" \
  /TargetServerName:"localhost,1433" \
  /TargetDatabaseName:"$database" \
  /TargetUser:sa \
  /TargetPassword:"$sa_password" \
  /TargetTrustServerCertificate:True \
  /Quiet:True >/dev/null
log "Imported in $((SECONDS - started)) s."

# Never let a local app run scheduled Amazon pulls against a copy of production.
sql -d "$database" -Q "SET NOCOUNT ON; UPDATE ops.SyncSettings SET IsPaused = 1, PausedAt = SYSDATETIMEOFFSET(), PausedBy = N'restore-local-db';" >/dev/null

log "Largest tables in $database:"
sql -d "$database" -s '|' -Q "SET NOCOUNT ON;
SELECT TOP (15) CONCAT(s.name, '.', t.name) AS TableName, SUM(p.rows) AS Rows
FROM sys.tables t
JOIN sys.schemas s ON s.schema_id = t.schema_id
JOIN sys.partitions p ON p.object_id = t.object_id AND p.index_id IN (0, 1)
GROUP BY s.name, t.name
ORDER BY SUM(p.rows) DESC;" | sed 's/^/  /'

log "Done. Connection: Server=localhost,1433;Database=$database;User Id=sa;TrustServerCertificate=True"
