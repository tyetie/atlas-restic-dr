# Restore Runbook — `atlas-restic-dr`

> **Sanitization notice:** Every host, bucket, repository URL, credential path,
> and webhook in this document is a placeholder (`<YOUR_...>` or `*.example`).
> Never store live secrets, tokens, or real network identifiers in this repo.

## 1. Scope & Safety Rules

- **Non-destructive first:** Always restore into `/tmp/restore-test` before
  copying anything onto live paths.
- **No blind overwrites:** Stop dependent services before replacing data files
  or databases.
- **Verify before cutover:** Check manifest SHA-256 checksums, file modes, and
  database integrity (`PRAGMA integrity_check` / test import) prior to switching
  production traffic.

## 2. Placeholder Legend

| Placeholder | Description |
| :--- | :--- |
| `atlas-host.example` | Hostname label stored in restic snapshots |
| `<YOUR_REGION>` | Object-storage region (e.g., cloud bucket region) |
| `<YOUR_STORAGE_DOMAIN>` | S3-compatible storage endpoint domain |
| `<YOUR_BUCKET_NAME>` | Bucket/container holding the restic repository |
| `<YOUR_PRIVATE_OVERLAY_HOST>` | Optional private overlay/VPN host if using REST/SFTP |
| `/etc/atlas-restic-dr/atlas-backup.env` | Root-only (`0600`) runtime config |
| `/etc/atlas-restic-dr/restic-password` | Root-only (`0600`) repository passphrase file |

## 3. Prerequisites & Credential Bootstrap

On a clean recovery host:

1. Install required tools:
   - `restic`
   - `sqlite3` (if restoring SQLite databases)
   - `mongorestore` (if restoring MongoDB archives)
   - `sha256sum`, `curl`, `python3` or `jq`
2. Retrieve the restic repository URL, backend credentials (if any), and the
   restic repository password from your **offline break-glass vault / password
   manager**.
3. Create a root-only config directory:

   ```bash
   sudo install -d -m 0700 /etc/atlas-restic-dr
   sudo install -m 0600 /dev/null /etc/atlas-restic-dr/restic-password
   # Populate /etc/atlas-restic-dr/restic-password securely without shell history
   sudo install -m 0600 configs/atlas-backup.env.example /etc/atlas-restic-dr/atlas-backup.env
   # Edit /etc/atlas-restic-dr/atlas-backup.env with real runtime values
   ```

4. Confirm repository reachability and list snapshots:

   ```bash
   set -a && source /etc/atlas-restic-dr/atlas-backup.env && set +a
   restic snapshots --tag atlas-backup
   ```

## 4. Scenario A — Automated Non-Destructive Restore Drill

Use `scripts/verify-restore.sh` to restore into `/tmp/restore-test`, verify
`manifests/SHA256SUMS`, and audit permissions (world-writable entries,
SUID/SGID bits, sensitive file modes, and `permissions-manifest.tsv`).

```bash
# Dry-run first
./scripts/verify-restore.sh --dry-run

# Restore latest snapshot and clean up automatically
sudo ./scripts/verify-restore.sh --snapshot latest --tag atlas-backup

# Keep restored files under /tmp/restore-test for manual inspection
sudo ./scripts/verify-restore.sh --snapshot latest --keep
```

Expected exit code: `0`, with `Permission audit passed with 0 findings.`

## 5. Scenario B — Single-File or Directory Restore

Never restore directly onto `/` or live directories.

```bash
set -a && source /etc/atlas-restic-dr/atlas-backup.env && set +a

TARGET="/tmp/restore-test/manual-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p -m 0700 "$TARGET"

restic restore latest \
  --tag atlas-backup \
  --target "$TARGET" \
  --include "/srv/atlas/<TARGET_SUBPATH>"

# Inspect restored files and permissions before copying into place
ls -laR "${TARGET}/srv/atlas/<TARGET_SUBPATH>"
```

When copying verified data back to a live location, preserve ownership and
permissions (`cp -a` or `rsync -aHAX`).

## 6. Scenario C — Database Restore

### MongoDB Archive Restore

1. Restore the staging dump into `/tmp/restore-test`:

   ```bash
   restic restore latest \
     --tag atlas-backup \
     --target /tmp/restore-test/mongo-drill \
     --include "/var/lib/atlas-restic-dr/staging/dumps/mongodb"
   ```

2. Verify the dump checksum against `manifests/SHA256SUMS`.
3. Restore into a **staging** database or instance first, then cut over:

   ```bash
   mongorestore \
     --uri="mongodb://<YOUR_DB_USER>:<YOUR_DB_PASSWORD>@<YOUR_MONGO_HOST>:27017" \
     --archive="/tmp/restore-test/mongo-drill/var/lib/atlas-restic-dr/staging/dumps/mongodb/mongo-<TIMESTAMP>.archive.gz" \
     --gzip \
     --drop
   ```

   For containerized MongoDB, stream via `docker exec -i <YOUR_MONGO_CONTAINER> mongorestore --archive --gzip`.

### SQLite Online Backup Restore

1. Restore the SQLite snapshot file from staging into `/tmp/restore-test`.
2. Validate integrity **before** touching the live service:

   ```bash
   sqlite3 /tmp/restore-test/sqlite-drill/.../app-<TIMESTAMP>.db "PRAGMA integrity_check;"
   # Expected output: ok
   ```

3. Stop the owning service cleanly.
4. Back up the existing live `.db`, `.db-wal`, and `.db-shm` files to a
   rollback directory.
5. Remove stale `-wal`/`-shm` sidecar files belonging to the replaced database.
6. Move the verified snapshot into place with `install -m 0600 -o <USER> -g <GROUP>`.
7. Restart the service and verify application health checks.

## 7. Scenario D — Bare-Metal / Fresh Host Rebuild

1. Provision a replacement host matching the target OS baseline.
2. Restore the latest snapshot to `/tmp/restore-test/rebuild`.
3. Review exported manifests under `staging/manifests/`:
   - `manifest-meta.json` — snapshot timestamp, host label, restic version
   - `packages.tsv` / `packages.txt` — installed package inventory
   - `systemd-enabled-units.txt` — previously enabled services
   - `docker-containers.tsv` — container names/images (secrets intentionally omitted)
4. Reinstall required packages and container images.
5. Restore application data, database dumps, and `/etc/atlas-restic-dr/` config
   from `/tmp/restore-test/rebuild` (re-inject secrets from the offline vault).
6. Re-enable and verify the backup systemd timer:

   ```bash
   sudo install -m 0755 scripts/atlas-backup.sh /usr/local/bin/atlas-backup.sh
   sudo install -m 0644 configs/atlas-backup.service.example /etc/systemd/system/atlas-backup.service
   sudo install -m 0644 configs/atlas-backup.timer.example /etc/systemd/system/atlas-backup.timer
   sudo systemctl daemon-reload
   sudo systemctl enable --now atlas-backup.timer
   systemctl list-timers atlas-backup.timer
   ```

7. Run one manual backup and one `verify-restore.sh` drill to confirm end-to-end
   operation.

## 8. Post-Restore Verification Checklist

- [ ] `manifests/SHA256SUMS` verification passes with zero mismatches
- [ ] Restored secrets and DB dumps are mode `0600` (not group/world-readable)
- [ ] Zero unexpected world-writable or SUID/SGID files introduced
- [ ] Database integrity checks pass (`PRAGMA integrity_check` = `ok`, collection counts validated)
- [ ] Application health checks pass and error logs are clean
- [ ] Discord webhook alert test succeeds
- [ ] Temporary `/tmp/restore-test/*` directories are cleaned up
- [ ] `atlas-backup.timer` is enabled and scheduled

## 9. Troubleshooting

- **Stale repository lock:** If a prior run crashed hard, verify no backup
  process is running (`pgrep -af atlas-backup`), then run `restic unlock`.
- **Env file rejected (world-accessible):** Ensure permissions are `0600`
  (`chmod 0600 /etc/atlas-restic-dr/atlas-backup.env`).
- **Missing Discord notifications:** Verify `ATLAS_DISCORD_WEBHOOK_URL` no
  longer contains `<YOUR_` and that outbound HTTPS is permitted.
- **SQLite hook fails integrity check:** Check disk space in `ATLAS_STAGING_DIR`
  and verify the source database itself is healthy.
