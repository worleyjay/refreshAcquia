#!/usr/bin/env bash
## Description: Refresh mapped Drupal multisites from Acquia into local DDEV
## Usage: acquia-refresh [all|site] [--plan|--database-only|--files-only]
## Example: ddev acquia-refresh dss --database-only
set -euo pipefail
umask 077

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
note() { printf '\n==> %s\n' "$*" >&2; }
safe_site() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; }
safe_db() { [[ "$1" =~ ^[a-z0-9][a-z0-9_]*$ ]] && [[ ${#1} -le 64 ]]; }
safe_env() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]*$ ]]; }
authenticate() {
  : "${ACQUIA_API_KEY:?Set ACQUIA_API_KEY in DDEV global config}"
  : "${ACQUIA_API_SECRET:?Set ACQUIA_API_SECRET in DDEV global config}"
  export ACLI_KEY="$ACQUIA_API_KEY" ACLI_SECRET="$ACQUIA_API_SECRET"
}
# Internal operations execute exclusively inside the DDEV web container.
case "${1:-}" in
  _environment|_download|_files|_databases)
    [[ "${IS_DDEV_PROJECT:-}" == true ]] || die "Internal operation requires DDEV."
    command -v acli >/dev/null || die "Acquia CLI missing in the DDEV web container."
    authenticate
    env_id=${ACQUIA_ENVIRONMENT_ID:-}
    safe_env "$env_id" || die "Set ACQUIA_ENVIRONMENT_ID in .ddev/config.local.yaml."
    case "$1" in
      _environment) printf '%s\n' "$env_id" ;;
      _databases)
        # Only display database names; avoid printing full API metadata.
        acli -n --no-ansi api:environments:database-list "$env_id" | jq -er '
          (if type=="array" then . else (._embedded.databases // .databases) end)
          | if type=="array" then . else error("Unrecognized database list") end
          | .[] | .name | strings'
        ;;
      _files)
        safe_site "${2:-}" || die "Invalid site directory."
        cd /var/www/html
        [[ -d "docroot/sites/$2" && ! -L "docroot/sites/$2" && ! -L "docroot/sites/$2/files" ]] || die "Missing or symlinked site directory."
        acli -n --no-ansi pull:files "$env_id" "$2"
        ;;
      _download)
        remote=${2:-}; target=${3:-}
        safe_db "$remote" || die "Invalid Acquia database name."
        [[ "$target" =~ ^/var/www/html/\.ddev/\.downloads/acquia-refresh\.[A-Za-z0-9]+/[A-Za-z0-9_]+\.sql\.gz$ ]] || die "Invalid download destination."
        for tool in jq curl gzip; do command -v "$tool" >/dev/null || die "$tool missing inside DDEV."; done
        # Use existing completed backup only: do not create a remote backup.
        data=$(acli -n --no-ansi api:environments:database-backup-list "$env_id" "$remote" --sort=-completed_at --limit=50)
        backup=$(printf '%s' "$data" | jq -er '
          (if type=="array" then . else (._embedded.backups // .backups) end)
          | if type=="array" then . else error("Unrecognized backup list") end
          | map(select(.completed_at != null and .completed_at != "" and .id != null))
          | sort_by(.completed_at) | last | .id // empty')
        [[ "$backup" =~ ^[0-9]+$ ]] || die "No completed backup found for $remote."
        note "Acquia database $remote, backup ID $backup"
        response=$(acli -n --no-ansi api:environments:database-backup-download "$env_id" "$remote" "$backup")
        url=$(printf '%s' "$response" | jq -er '.url | strings | select(startswith("https://"))')
        curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --output "$target" "$url"
        [[ -s "$target" ]] && gzip -t "$target" || die "Invalid database archive for $remote."
        ;;
    esac
    exit 0
    ;;
esac

usage() {
  cat <<'HELP'
ddev acquia-refresh [all|SITE] [--plan] [--database-only|--files-only]
ddev acquia-refresh --list-databases
Default: all mapped sites, database and public files.
--plan shows mappings without importing or copying.
--list-databases lists remote database names using the configured environment.
HELP
}

target=all; target_set=no; mode=both; plan=no; list=no
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --plan) plan=yes ;;
    --list-databases) list=yes ;;
    --database-only) [[ "$mode" == both ]] || die "Choose only one mode."; mode=db ;;
    --files-only) [[ "$mode" == both ]] || die "Choose only one mode."; mode=files ;;
    -*) die "Unknown option: $1" ;;
    *) [[ "$target_set" == no ]] && safe_site "$1" || die "Specify a single site or all."; target=$1; target_set=yes ;;
  esac
  shift
done
root=$(git rev-parse --show-toplevel 2>/dev/null) || die "Run from your Drupal Git repository."
cd "$root"
[[ -f .ddev/config.yaml && -d docroot/sites ]] || die "Expected a DDEV project with docroot/sites."
helper=/var/www/html/.ddev/.refresh-acquia/engine.sh
if [[ "$list" == yes ]]; then
  ddev exec --raw bash "$helper" _databases
  exit
fi
map=.ddev/acquia-sites.local.csv
[[ -f "$map" ]] || die "Create $map using the supplied example."
sites=(); remotes=(); locals=(); selected=(); count=0; matches=0
while IFS=, read -r site remote local extra || [[ -n "${site:-}" ]]; do
  [[ -z "$site" || "$site" == \#* ]] && continue
  safe_site "$site" && [[ "$site" != all ]] && safe_db "$remote" && safe_db "$local" && [[ -z "$extra" ]] || die "Invalid map row: use site,remote_database,local_database."
  [[ "$remote" != replace_* ]] || die "Replace sample Acquia database names before use."
  case "$local" in mysql|information_schema|performance_schema|sys) die "System database not permitted." ;; esac
  [[ -d "docroot/sites/$site" && -f "docroot/sites/$site/settings.php" && ! -L "docroot/sites/$site" && ! -L "docroot/sites/$site/files" ]] || die "Missing settings.php or symlinked path for $site."
  for ((i=0;i<count;i++)); do
    [[ "${sites[i]}" != "$site" && "${locals[i]}" != "$local" && "${remotes[i]}" != "$remote" ]] || die "Duplicate site or database mapping."
  done
  sites+=("$site"); remotes+=("$remote"); locals+=("$local")
  if [[ "$target" == all || "$target" == "$site" ]]; then selected+=("$count"); matches=$((matches+1)); fi
  count=$((count+1))
done < "$map"
[[ "$matches" -gt 0 ]] || die "No matching sites."
printf 'Mode: %s\n%-26s %-26s %s\n' "$mode" Site Acquia_database Local_database
for i in "${selected[@]}"; do printf '%-26s %-26s %s\n' "${sites[i]}" "${remotes[i]}" "${locals[i]}"; done
[[ "$plan" == no ]] || exit 0

environment=$(ddev exec --raw bash "$helper" _environment)
safe_env "$environment" || die "Could not determine environment."
if [[ -n "${REFRESH_ACQUIA_EXPECTED_ENVIRONMENT:-}" && "$environment" != "$REFRESH_ACQUIA_EXPECTED_ENVIRONMENT" ]]; then
  die "The active DDEV environment ($environment) does not match the expected environment ($REFRESH_ACQUIA_EXPECTED_ENVIRONMENT). Restart DDEV and verify your local configuration."
fi
printf '\nAcquia source: %s\nThis replaces selected local databases and may overwrite public files.\n' "$environment"
printf 'Use only data approved for local development. Back up local-only files separately.\n'
# The app displays a native confirmation dialog before setting this flag.
# Keep the terminal confirmation for direct command-line use.
if [[ "${REFRESH_ACQUIA_UI_CONFIRMED:-}" == 1 ]]; then
  [[ -n "${REFRESH_ACQUIA_EXPECTED_ENVIRONMENT:-}" && "$environment" == "$REFRESH_ACQUIA_EXPECTED_ENVIRONMENT" ]] || die "GUI confirmation requires the matching environment."
  printf 'Confirmed in refreshAcquia.\n'
else
  printf 'Type REFRESH to proceed: '
  read -r confirmation
  [[ "$confirmation" == REFRESH ]] || die "Cancelled."
fi
stage=
cleanup() { [[ -z "$stage" ]] || rm -rf -- "$stage"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ "$mode" != files ]]; then
  mkdir -p .ddev/.downloads
  stage=$(mktemp -d .ddev/.downloads/acquia-refresh.XXXXXXXX)
  git check-ignore -q "$stage/probe.sql.gz" || die "Download directory is not ignored by Git. See README."
  for i in "${selected[@]}"; do
    note "Downloading ${sites[i]} database"
    ddev exec --raw bash "$helper" _download "${remotes[i]}" "/var/www/html/$stage/${locals[i]}.sql.gz"
    [[ -s "$stage/${locals[i]}.sql.gz" ]] || die "Backup not visible on host; check DDEV mount."
    gzip -t "$stage/${locals[i]}.sql.gz"
    # Reject dumps with explicit database-selection/schema-management statements.
    # Standard Acquia single-database dumps should not require these.
    if ! gzip -dc "$stage/${locals[i]}.sql.gz" | awk '
      { line=toupper($0); if (line ~ /^[[:space:]]*(\/\*![0-9]+[[:space:]]*)?(USE[[:space:]]|((CREATE|DROP|ALTER)[[:space:]]+(DATABASE|SCHEMA)[[:space:]]))/) bad=1 }
      END { exit (bad ? 1 : 0) }'; then
      die "Dump for ${sites[i]} contains database-selection or database-management statements; inspect it before importing."
    fi
  done
  snapshot="pre-acquia-$(date +%Y%m%d-%H%M%S)"
  note "Creating local DDEV snapshot $snapshot"
  ddev snapshot --name "$snapshot"
  for i in "${selected[@]}"; do
    note "Importing ${sites[i]} into local database ${locals[i]}"
    ddev import-db --database="${locals[i]}" --file="$stage/${locals[i]}.sql.gz"
  done
fi
if [[ "$mode" != db ]]; then
  for i in "${selected[@]}"; do
    note "Pulling public files for ${sites[i]}"
    ddev exec --raw bash "$helper" _files "${sites[i]}"
  done
fi
note "Completed selected sites. No remote restore, push, or code change was requested."
[[ "$mode" == files ]] || printf 'Local database snapshot: %s\n' "$snapshot"
printf 'Verify local Drupal settings and rebuild caches per local site URI.\n'
