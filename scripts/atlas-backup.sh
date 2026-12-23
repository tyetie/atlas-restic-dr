#!/usr/bin/env bash
# atlas-backup.sh — Automated backup orchestrator for atlas-restic-dr.
#
# Runs optional pre-backup dump hooks (MongoDB / SQLite), exports sanitized
# host manifests, executes restic backup/forget/check, and sends Discord webhook
# notifications via ERR/EXIT traps.
#
# All values use sanitized placeholders or environment variables.
# Configure runtime secrets in /etc/atlas-restic-dr/atlas-backup.env (mode 0600).

set -Eeuo pipefail
umask 077

SCRIPT_NAME="$(basename "$0")"
START_EPOCH="$(date +%s)"
TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
CURRENT_STAGE="init"
FAILED_LINE=""
FAILED_CMD=""
TEMP_FILES=()

# Optional environment file (must not be world-readable).
ENV_FILE="${ATLAS_BACKUP_ENV_FILE:-/etc/atlas-restic-dr/atlas-backup.env}"
if [[ -f "$ENV_FILE" ]]; then
  env_perms="$(stat -c '%a' "$ENV_FILE" 2>/dev/null || echo "")"
  if [[ -n "$env_perms" ]] && (( (8#${env_perms} & 8#007) != 0 )); then
    printf '[%s] ERROR: env file %s is world-accessible (mode %s); expected 0600\n' \
      "$SCRIPT_NAME" "$ENV_FILE" "$env_perms" >&2
    exit 1
  fi
  # shellcheck source=/dev/null
  source "$ENV_FILE"
fi

# Configuration (override via ENV_FILE or environment variables).
BACKUP_TAG="${ATLAS_BACKUP_TAG:-atlas-backup}"
HOSTNAME_LABEL="${ATLAS_HOSTNAME_LABEL:-$(hostname -s)}"
STAGING_DIR="${ATLAS_STAGING_DIR:-/var/lib/atlas-restic-dr/staging}"
SOURCE_PATHS_RAW="${ATLAS_BACKUP_PATHS:-/srv/atlas}"
EXCLUDES_FILE="${ATLAS_EXCLUDES_FILE:-/etc/atlas-restic-dr/restic-excludes.txt}"
LOCK_FILE="${ATLAS_LOCK_FILE:-/run/lock/atlas-restic-dr.lock}"
DRY_RUN="${ATLAS_DRY_RUN:-0}"

# Restic settings.
RESTIC_REPOSITORY="${RESTIC_REPOSITORY:-}"
RESTIC_PASSWORD_FILE="${RESTIC_PASSWORD_FILE:-/etc/atlas-restic-dr/restic-password}"
RESTIC_ONE_FILE_SYSTEM="${RESTIC_ONE_FILE_SYSTEM:-1}"
KEEP_DAILY="${ATLAS_KEEP_DAILY:-7}"
KEEP_WEEKLY="${ATLAS_KEEP_WEEKLY:-4}"
KEEP_MONTHLY="${ATLAS_KEEP_MONTHLY:-6}"
KEEP_YEARLY="${ATLAS_KEEP_YEARLY:-2}"
CHECK_READ_DATA_SUBSET="${ATLAS_CHECK_READ_DATA_SUBSET:-5%}"

# Pre-backup hook flags (disabled by default until configured).
ENABLE_MONGO_DUMP="${ATLAS_ENABLE_MONGO_DUMP:-0}"
MONGO_MODE="${ATLAS_MONGO_MODE:-local}" # "local" or "docker"
MONGO_URI="${ATLAS_MONGO_URI:-}"
MONGO_CONTAINER="${ATLAS_MONGO_CONTAINER:-<YOUR_MONGO_CONTAINER>}"
MONGO_DB="${ATLAS_MONGO_DB:-}"

ENABLE_SQLITE_BACKUP="${ATLAS_ENABLE_SQLITE_BACKUP:-0}"
SQLITE_DB_PATHS_RAW="${ATLAS_SQLITE_DB_PATHS:-}"

# Discord alerting (optional; skipped if empty or still a placeholder).
DISCORD_WEBHOOK_URL="${ATLAS_DISCORD_WEBHOOK_URL:-}"
NOTIFY_ON_SUCCESS="${ATLAS_NOTIFY_ON_SUCCESS:-1}"

log() {
  printf '%s [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$SCRIPT_NAME" "$*"
}

die() {
  log "ERROR: $*" >&2
  exit 1
}

is_placeholder() {
  local value="${1:-}"
  [[ -z "$value" || "$value" == *"<YOUR_"* ]]
}

send_discord_notification() {
  local status="$1"
  local message="$2"

  if is_placeholder "$DISCORD_WEBHOOK_URL"; then
    log "Discord webhook not configured; skipping notification."
    return 0
  fi

  if ! command -v curl >/dev/null 2>&1; then
    log "WARN: curl not found; unable to send Discord notification." >&2
    return 0
  fi

  local payload_file
  payload_file="$(mktemp)"
  TEMP_FILES+=("$payload_file")

  if command -v python3 >/dev/null 2>&1; then
    python3 - "$status" "$HOSTNAME_LABEL" "$BACKUP_TAG" "$message" >"$payload_file" <<'PY'
import json
import sys

status, host, tag, message = sys.argv[1:5]
prefix = "OK" if status == "success" else "FAIL"
content = f"[{prefix}] atlas-restic-dr | host={host} | tag={tag}\n{message}"
print(json.dumps({"content": content[:1900]}))
PY
  elif command -v jq >/dev/null 2>&1; then
    local prefix="FAIL"
    [[ "$status" == "success" ]] && prefix="OK"
    jq -n \
      --arg content "[${prefix}] atlas-restic-dr | host=${HOSTNAME_LABEL} | tag=${BACKUP_TAG}"$'\n'"${message}" \
      '{content: ($content | .[0:1900])}' >"$payload_file"
  else
    log "WARN: neither python3 nor jq available; skipping Discord webhook." >&2
    return 0
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY_RUN: would send Discord notification (${status}): ${message}"
    return 0
  fi

  if ! curl --fail --silent --show-error --max-time 15 \
    -H "Content-Type: application/json" \
    --data-binary @"$payload_file" \
    "$DISCORD_WEBHOOK_URL" >/dev/null; then
    log "WARN: Discord webhook delivery failed." >&2
  fi
}

on_err() {
  local exit_code=$?
  FAILED_LINE="${BASH_LINENO[0]:-unknown}"
  FAILED_CMD="${BASH_COMMAND:-unknown}"
  log "ERROR: stage='${CURRENT_STAGE}' failed at line ${FAILED_LINE} (exit ${exit_code}): ${FAILED_CMD}" >&2
}

on_exit() {
  local exit_code=$?
  local end_epoch duration summary
  end_epoch="$(date +%s)"
  duration=$(( end_epoch - START_EPOCH ))

  if (( exit_code == 0 )); then
    if [[ "$NOTIFY_ON_SUCCESS" == "1" ]]; then
      summary="Backup completed cleanly in ${duration}s (timestamp=${TIMESTAMP}, subset_check=${CHECK_READ_DATA_SUBSET})."
      send_discord_notification "success" "$summary"
    fi
  else
    summary="Backup failed in stage='${CURRENT_STAGE}' (exit=${exit_code}, line=${FAILED_LINE:-unknown}, duration=${duration}s)."
    send_discord_notification "failure" "$summary"
  fi

  local f
  for f in "${TEMP_FILES[@]:-}"; do
    [[ -n "$f" && -e "$f" ]] && rm -f "$f"
  done

  return "$exit_code"
}

trap on_err ERR
trap on_exit EXIT

validate_positive_int() {
  local name="$1"
  local value="$2"
  [[ "$value" =~ ^[0-9]+$ ]] && (( value > 0 )) || die "${name} must be a positive integer (got '${value}')"
}

check_prerequisites() {
  CURRENT_STAGE="prerequisites"
  log "Checking prerequisites."

  validate_positive_int "ATLAS_KEEP_DAILY" "$KEEP_DAILY"
  validate_positive_int "ATLAS_KEEP_WEEKLY" "$KEEP_WEEKLY"
  validate_positive_int "ATLAS_KEEP_MONTHLY" "$KEEP_MONTHLY"
  validate_positive_int "ATLAS_KEEP_YEARLY" "$KEEP_YEARLY"

  if [[ "$DRY_RUN" != "1" ]]; then
    command -v restic >/dev/null 2>&1 || die "restic binary not found in PATH"
    is_placeholder "$RESTIC_REPOSITORY" && die "RESTIC_REPOSITORY is unset or still a placeholder"
    [[ -r "$RESTIC_PASSWORD_FILE" ]] || die "RESTIC_PASSWORD_FILE not readable: ${RESTIC_PASSWORD_FILE}"
    [[ -r "$EXCLUDES_FILE" ]] || die "ATLAS_EXCLUDES_FILE not readable: ${EXCLUDES_FILE}"
  fi

  if [[ "$DRY_RUN" != "1" ]]; then
    mkdir -p \
      "${STAGING_DIR}" \
      "${STAGING_DIR}/dumps/mongodb" \
      "${STAGING_DIR}/dumps/sqlite" \
      "${STAGING_DIR}/manifests"
    chmod 0700 \
      "${STAGING_DIR}" \
      "${STAGING_DIR}/dumps/mongodb" \
      "${STAGING_DIR}/dumps/sqlite" \
      "${STAGING_DIR}/manifests"
  fi
}

acquire_lock() {
  CURRENT_STAGE="lock"
  if ! command -v flock >/dev/null 2>&1; then
    log "WARN: flock not found; proceeding without lockfile." >&2
    return 0
  fi

  local lock_dir
  lock_dir="$(dirname "$LOCK_FILE")"
  if [[ ! -d "$lock_dir" ]]; then
    LOCK_FILE="${TMPDIR:-/tmp}/atlas-restic-dr.lock"
  fi

  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    die "Another backup instance holds lock ${LOCK_FILE}"
  fi
}

run_prebackup_mongo_dump() {
  CURRENT_STAGE="prebackup-mongodb"
  if [[ "$ENABLE_MONGO_DUMP" != "1" ]]; then
    log "MongoDB dump hook disabled (set ATLAS_ENABLE_MONGO_DUMP=1 to enable)."
    return 0
  fi

  local dump_file="${STAGING_DIR}/dumps/mongodb/mongo-${TIMESTAMP}.archive.gz"
  log "Running MongoDB pre-backup dump (mode=${MONGO_MODE})."

  # NOTE: Backing up live MongoDB data files directly can capture torn state.
  # Always dump via mongodump --archive --gzip into staging and exclude raw
  # /var/lib/mongodb/** paths in restic-excludes.txt.
  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY_RUN: would write MongoDB archive to ${dump_file}"
    return 0
  fi

  case "$MONGO_MODE" in
    local)
      command -v mongodump >/dev/null 2>&1 || die "mongodump not found in PATH"
      is_placeholder "$MONGO_URI" && die "ATLAS_MONGO_URI is unset or still a placeholder"
      local args=("--uri=${MONGO_URI}" "--archive=${dump_file}" "--gzip")
      [[ -n "$MONGO_DB" && "$MONGO_DB" != *"<YOUR_"* ]] && args+=("--db=${MONGO_DB}")
      mongodump "${args[@]}"
      ;;
    docker)
      command -v docker >/dev/null 2>&1 || die "docker not found in PATH"
      is_placeholder "$MONGO_CONTAINER" && die "ATLAS_MONGO_CONTAINER is unset or still a placeholder"
      local dargs=("exec" "$MONGO_CONTAINER" "mongodump" "--archive" "--gzip")
      if [[ -n "$MONGO_URI" && "$MONGO_URI" != *"<YOUR_"* ]]; then
        dargs+=("--uri=${MONGO_URI}")
      fi
      if [[ -n "$MONGO_DB" && "$MONGO_DB" != *"<YOUR_"* ]]; then
        dargs+=("--db=${MONGO_DB}")
      fi
      docker "${dargs[@]}" >"$dump_file"
      ;;
    *)
      die "Unsupported ATLAS_MONGO_MODE: ${MONGO_MODE} (expected 'local' or 'docker')"
      ;;
  esac

  chmod 0600 "$dump_file"
  log "MongoDB dump created: ${dump_file}"
}

run_prebackup_sqlite_backup() {
  CURRENT_STAGE="prebackup-sqlite"
  if [[ "$ENABLE_SQLITE_BACKUP" != "1" ]]; then
    log "SQLite backup hook disabled (set ATLAS_ENABLE_SQLITE_BACKUP=1 to enable)."
    return 0
  fi

  # NOTE: Never copy a live SQLite database with cp/rsync while writers are
  # active — WAL/SHM files can diverge from the main .db file and corrupt the
  # snapshot. Use SQLite's online backup API (.backup) and verify integrity.
  if [[ -z "$SQLITE_DB_PATHS_RAW" ]]; then
    die "ATLAS_ENABLE_SQLITE_BACKUP=1 requires ATLAS_SQLITE_DB_PATHS (colon-separated paths)"
  fi

  if [[ "$DRY_RUN" != "1" ]]; then
    command -v sqlite3 >/dev/null 2>&1 || die "sqlite3 not found in PATH"
  fi

  local -a db_paths=()
  IFS=':' read -r -a db_paths <<<"$SQLITE_DB_PATHS_RAW"

  local db_path base_name out_file integrity
  for db_path in "${db_paths[@]}"; do
    [[ -n "$db_path" ]] || continue
    base_name="$(basename "$db_path")"
    out_file="${STAGING_DIR}/dumps/sqlite/${base_name%.db}-${TIMESTAMP}.db"

    if [[ "$DRY_RUN" == "1" ]]; then
      log "DRY_RUN: would run sqlite3 online .backup for ${db_path} -> ${out_file}"
      continue
    fi

    [[ -r "$db_path" ]] || die "SQLite database not readable: ${db_path}"
    sqlite3 "$db_path" ".backup '${out_file}'"
    integrity="$(sqlite3 "$out_file" "PRAGMA integrity_check;")"
    [[ "$integrity" == "ok" ]] || die "SQLite integrity_check failed for ${out_file}: ${integrity}"
    chmod 0600 "$out_file"
    log "SQLite online backup verified: ${out_file}"
  done
}

export_manifests() {
  CURRENT_STAGE="manifests"
  local manifest_dir="${STAGING_DIR}/manifests"
  log "Exporting host and inventory manifests."

  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY_RUN: would export manifests into ${manifest_dir}"
    return 0
  fi

  local restic_ver="unavailable"
  if command -v restic >/dev/null 2>&1; then
    restic_ver="$(restic version 2>/dev/null || echo "unknown")"
  fi

  cat >"${manifest_dir}/manifest-meta.json" <<EOF
{
  "schema_version": 1,
  "timestamp_utc": "${TIMESTAMP}",
  "hostname_label": "${HOSTNAME_LABEL}",
  "backup_tag": "${BACKUP_TAG}",
  "restic_version": "${restic_ver}"
}
EOF

  if command -v systemctl >/dev/null 2>&1; then
    systemctl list-unit-files --state=enabled --no-pager \
      >"${manifest_dir}/systemd-enabled-units.txt" 2>/dev/null || true
  fi

  if command -v dpkg-query >/dev/null 2>&1; then
    dpkg-query -W -f='${binary:Package}\t${Version}\n' | sort \
      >"${manifest_dir}/packages.tsv" 2>/dev/null || true
  elif command -v rpm >/dev/null 2>&1; then
    rpm -qa | sort >"${manifest_dir}/packages.txt" 2>/dev/null || true
  fi

  # Deliberately omits container env vars and secrets (names/images/status only).
  if command -v docker >/dev/null 2>&1; then
    docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' | sort \
      >"${manifest_dir}/docker-containers.tsv" 2>/dev/null || true
  fi

  # Record permissions for staged artifacts so verify-restore.sh can audit them.
  local perms_file="${manifest_dir}/permissions-manifest.tsv"
  : >"$perms_file"
  find "$STAGING_DIR" -maxdepth 4 \( -type f -o -type d \) -print0 \
    | sort -z \
    | while IFS= read -r -d '' entry; do
        local mode rel
        mode="$(stat -c '%a' "$entry")"
        rel="${entry#"${STAGING_DIR}"/}"
        [[ "$rel" == "$entry" ]] && rel="."
        printf '%s\t%s\n' "$mode" "$rel" >>"$perms_file"
      done

  # Generate SHA-256 checksums for all staged dumps and manifests.
  local checksums_file="${manifest_dir}/SHA256SUMS"
  (
    cd "$STAGING_DIR"
    find dumps manifests -type f ! -name 'SHA256SUMS' -print0 \
      | sort -z \
      | xargs -0 -r sha256sum >"$checksums_file"
  )

  chmod 0600 "$manifest_dir"/*
  log "Manifests exported and checksummed in ${manifest_dir}"
}

run_restic_backup() {
  CURRENT_STAGE="restic-backup"
  export RESTIC_REPOSITORY RESTIC_PASSWORD_FILE

  local -a paths=()
  IFS=':' read -r -a paths <<<"$SOURCE_PATHS_RAW"
  paths+=("$STAGING_DIR")

  local -a backup_args=(
    backup
    --tag "$BACKUP_TAG"
    --host "$HOSTNAME_LABEL"
    --exclude-file "$EXCLUDES_FILE"
  )
  if [[ "$RESTIC_ONE_FILE_SYSTEM" == "1" ]]; then
    backup_args+=(--one-file-system)
  fi
  backup_args+=("${paths[@]}")

  log "Running restic backup (tag=${BACKUP_TAG}, host=${HOSTNAME_LABEL})."
  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY_RUN: restic ${backup_args[*]}"
    return 0
  fi

  restic "${backup_args[@]}"
}

run_restic_forget() {
  CURRENT_STAGE="restic-forget"
  local -a forget_args=(
    forget
    --tag "$BACKUP_TAG"
    --host "$HOSTNAME_LABEL"
    --keep-daily "$KEEP_DAILY"
    --keep-weekly "$KEEP_WEEKLY"
    --keep-monthly "$KEEP_MONTHLY"
    --keep-yearly "$KEEP_YEARLY"
    --prune
  )

  log "Applying retention policy and pruning repository."
  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY_RUN: restic ${forget_args[*]}"
    return 0
  fi

  restic "${forget_args[@]}"
}

run_restic_check() {
  CURRENT_STAGE="restic-check"
  local -a check_args=(
    check
    --read-data-subset "$CHECK_READ_DATA_SUBSET"
  )

  log "Verifying repository integrity (read-data-subset=${CHECK_READ_DATA_SUBSET})."
  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY_RUN: restic ${check_args[*]}"
    return 0
  fi

  restic "${check_args[@]}"
}

main() {
  log "Starting atlas-backup run (timestamp=${TIMESTAMP}, dry_run=${DRY_RUN})."
  acquire_lock
  check_prerequisites
  run_prebackup_mongo_dump
  run_prebackup_sqlite_backup
  export_manifests
  run_restic_backup
  run_restic_forget
  run_restic_check
  CURRENT_STAGE="complete"
  log "atlas-backup run completed successfully."
}

main "$@"
