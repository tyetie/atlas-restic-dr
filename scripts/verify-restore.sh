#!/usr/bin/env bash
# verify-restore.sh — Non-destructive restore verification for atlas-restic-dr.
#
# Restores a snapshot exclusively inside /tmp/restore-test (never touching live
# paths), verifies manifest SHA-256 checksums, and audits file permissions for
# world-writable entries, SUID/SGID bits, and overly permissive sensitive files.

set -Eeuo pipefail
umask 077

SCRIPT_NAME="$(basename "$0")"
ALLOWED_BASE="/tmp/restore-test"
RESTORE_TARGET="${ATLAS_RESTORE_TARGET:-${ALLOWED_BASE}}"
SNAPSHOT_ID="${ATLAS_SNAPSHOT_ID:-latest}"
BACKUP_TAG="${ATLAS_BACKUP_TAG:-atlas-backup}"
KEEP_RESTORE=0
DRY_RUN="${ATLAS_DRY_RUN:-0}"
STRICT_PERMS=1
CREATED_RUN_DIR=""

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

RESTIC_REPOSITORY="${RESTIC_REPOSITORY:-}"
RESTIC_PASSWORD_FILE="${RESTIC_PASSWORD_FILE:-/etc/atlas-restic-dr/restic-password}"

log() {
  printf '%s [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$SCRIPT_NAME" "$*"
}

die() {
  log "ERROR: $*" >&2
  exit 1
}

usage() {
  cat <<EOF
Usage: ${SCRIPT_NAME} [OPTIONS]

Non-destructively restores a restic snapshot to /tmp/restore-test and checks
file integrity and permissions.

Options:
  --snapshot <id|latest>   Snapshot to restore (default: latest)
  --target <path>          Restore root (must be under ${ALLOWED_BASE})
  --tag <tag>              Filter snapshots by tag (default: ${BACKUP_TAG})
  --keep                   Keep restored files after verification
  --warn-only-perms        Report permission findings without failing
  --dry-run                Print planned actions without restoring
  -h, --help               Show this help message
EOF
}

is_placeholder() {
  local value="${1:-}"
  [[ -z "$value" || "$value" == *"<YOUR_"* ]]
}

parse_args() {
  while (( $# > 0 )); do
    case "$1" in
      --snapshot)
        [[ $# -ge 2 ]] || die "--snapshot requires a value"
        SNAPSHOT_ID="$2"
        shift 2
        ;;
      --target)
        [[ $# -ge 2 ]] || die "--target requires a value"
        RESTORE_TARGET="$2"
        shift 2
        ;;
      --tag)
        [[ $# -ge 2 ]] || die "--tag requires a value"
        BACKUP_TAG="$2"
        shift 2
        ;;
      --keep)
        KEEP_RESTORE=1
        shift
        ;;
      --warn-only-perms)
        STRICT_PERMS=0
        shift
        ;;
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1"
        ;;
    esac
  done
}

validate_safe_target() {
  local target="$1"

  # Reject empty paths, path traversal, or targets outside /tmp/restore-test.
  [[ -n "$target" ]] || die "Restore target must not be empty"
  [[ "$target" != *".."* ]] || die "Restore target must not contain '..': ${target}"
  [[ "$target" == "$ALLOWED_BASE" || "$target" == "${ALLOWED_BASE}/"* ]] \
    || die "Safety check failed: target must be under ${ALLOWED_BASE} (got ${target})"

  if [[ -L "$target" ]]; then
    die "Safety check failed: restore target must not be a symlink: ${target}"
  fi
}

cleanup() {
  if [[ "$KEEP_RESTORE" == "0" && -n "$CREATED_RUN_DIR" && -d "$CREATED_RUN_DIR" ]]; then
    if [[ "$CREATED_RUN_DIR" == "${ALLOWED_BASE}/"* ]]; then
      rm -rf "$CREATED_RUN_DIR"
      log "Cleaned up temporary restore directory: ${CREATED_RUN_DIR}"
    fi
  fi
}
trap cleanup EXIT

restore_snapshot() {
  local run_dir="$1"
  export RESTIC_REPOSITORY RESTIC_PASSWORD_FILE

  local -a args=(
    restore "$SNAPSHOT_ID"
    --target "$run_dir"
    --tag "$BACKUP_TAG"
  )

  log "Restoring snapshot '${SNAPSHOT_ID}' into '${run_dir}'."
  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY_RUN: restic ${args[*]}"
    return 0
  fi

  command -v restic >/dev/null 2>&1 || die "restic binary not found in PATH"
  is_placeholder "$RESTIC_REPOSITORY" && die "RESTIC_REPOSITORY is unset or still a placeholder"
  [[ -r "$RESTIC_PASSWORD_FILE" ]] || die "RESTIC_PASSWORD_FILE not readable: ${RESTIC_PASSWORD_FILE}"

  restic "${args[@]}"
}

verify_checksums() {
  local run_dir="$1"
  local -a sum_files=()
  mapfile -d '' -t sum_files < <(find "$run_dir" -type f -path '*/manifests/SHA256SUMS' -print0)

  if (( ${#sum_files[@]} == 0 )); then
    log "WARN: No manifests/SHA256SUMS found in restored snapshot; skipping checksum check."
    return 0
  fi

  local sum_file staging_root
  for sum_file in "${sum_files[@]}"; do
    staging_root="$(dirname "$(dirname "$sum_file")")"
    log "Verifying SHA-256 checksums using ${sum_file}"
    (
      cd "$staging_root"
      sha256sum -c "$sum_file"
    )
  done
  log "All manifest SHA-256 checksums verified."
}

audit_permissions() {
  local run_dir="$1"
  local findings=0

  # 1. Flag world-writable files or directories (excluding symlinks).
  local -a world_writable=()
  mapfile -d '' -t world_writable < <(find "$run_dir" ! -type l -perm -0002 -print0)
  if (( ${#world_writable[@]} > 0 )); then
    log "PERM ERROR: Found ${#world_writable[@]} world-writable path(s):"
    printf '  %s\n' "${world_writable[@]}" >&2
    findings=$(( findings + ${#world_writable[@]} ))
  fi

  # 2. Flag unexpected SUID/SGID bits.
  local -a privileged=()
  mapfile -d '' -t privileged < <(find "$run_dir" -type f -perm /6000 -print0)
  if (( ${#privileged[@]} > 0 )); then
    log "PERM ERROR: Found ${#privileged[@]} SUID/SGID file(s):"
    printf '  %s\n' "${privileged[@]}" >&2
    findings=$(( findings + ${#privileged[@]} ))
  fi

  # 3. Verify sensitive files (dumps, keys, env, databases) are not group/world accessible.
  local -a sensitive_files=()
  mapfile -d '' -t sensitive_files < <(
    find "$run_dir" -type f \( \
      -name '*.env' -o \
      -name '*.key' -o \
      -name '*.pem' -o \
      -name '*password*' -o \
      -name '*.archive.gz' -o \
      -name '*.db' -o \
      -name '*.sqlite' -o \
      -name '*.sqlite3' \
    \) -print0
  )

  local file mode
  for file in "${sensitive_files[@]}"; do
    mode="$(stat -c '%a' "$file")"
    if (( (8#${mode} & 8#077) != 0 )); then
      log "PERM ERROR: Sensitive file is group/world-accessible (mode ${mode}): ${file}"
      findings=$(( findings + 1 ))
    fi
  done

  # 4. Cross-check permissions against manifests/permissions-manifest.tsv if present.
  local -a perm_manifests=()
  mapfile -d '' -t perm_manifests < <(find "$run_dir" -type f -path '*/manifests/permissions-manifest.tsv' -print0)
  local manifest_file staging_root expected_mode rel_path full_path actual_mode
  for manifest_file in "${perm_manifests[@]}"; do
    staging_root="$(dirname "$(dirname "$manifest_file")")"
    while IFS=$'\t' read -r expected_mode rel_path; do
      [[ -n "$expected_mode" && -n "$rel_path" ]] || continue
      if [[ "$rel_path" == "." ]]; then
        full_path="$staging_root"
      else
        full_path="${staging_root}/${rel_path}"
      fi
      [[ -e "$full_path" ]] || continue
      actual_mode="$(stat -c '%a' "$full_path")"
      if [[ "$actual_mode" != "$expected_mode" ]]; then
        log "PERM ERROR: Mode mismatch for ${rel_path} (expected ${expected_mode}, got ${actual_mode})"
        findings=$(( findings + 1 ))
      fi
    done <"$manifest_file"
  done

  # 5. Report broken symlinks as warnings.
  local -a broken_links=()
  mapfile -d '' -t broken_links < <(find "$run_dir" -xtype l -print0)
  if (( ${#broken_links[@]} > 0 )); then
    log "WARN: Found ${#broken_links[@]} broken symlink(s):"
    printf '  %s\n' "${broken_links[@]}" >&2
  fi

  if (( findings > 0 )); then
    if [[ "$STRICT_PERMS" == "1" ]]; then
      die "Permission audit failed with ${findings} finding(s)."
    fi
    log "WARN: Permission audit recorded ${findings} finding(s) (warn-only mode)."
  else
    log "Permission audit passed with 0 findings."
  fi
}

main() {
  parse_args "$@"
  validate_safe_target "$RESTORE_TARGET"

  local run_id
  run_id="run-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  local run_dir="${RESTORE_TARGET}/${run_id}"

  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY_RUN: would create ${run_dir}, restore snapshot '${SNAPSHOT_ID}', verify checksums, and audit permissions."
    restore_snapshot "$run_dir"
    return 0
  fi

  mkdir -p "$RESTORE_TARGET" "$run_dir"
chmod 0700 "$RESTORE_TARGET" "$run_dir"
  CREATED_RUN_DIR="$run_dir"

  restore_snapshot "$run_dir"

  local file_count
  file_count="$(find "$run_dir" -type f | wc -l)"
  (( file_count > 0 )) || die "Restored snapshot contains 0 files in ${run_dir}"
  log "Restored ${file_count} file(s) into ${run_dir}."

  verify_checksums "$run_dir"
  audit_permissions "$run_dir"

  log "Restore verification completed successfully."
}

main "$@"
