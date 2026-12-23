# atlas-restic-dr

`atlas-restic-dr` is a hardened, sanitized Linux backup and disaster-recovery blueprint that orchestrates consistent database dumps, host manifest exports, encrypted Restic-over-SFTP backups, retention pruning, and webhook alerting under `systemd`. It pairs automated backups with a non-destructive restore verifier targeting `/tmp/restore-test` and a CI policy suite enforcing script safety, security scanning, and placeholder hygiene.

> **Sanitization notice:** All endpoints, hosts, paths, and webhook values in this repository are strictly sanitized placeholders (`<YOUR_...>` or `*.example`). Never commit real IPs, tailnet names, webhooks, credentials, or populated `.env` files.

## Architecture Flow

```mermaid
flowchart LR
    Host["Primary Host (atlas-host.example): Live App Data, MongoDB, SQLite"]
    Hooks["Pre-Backup Hooks: mongodump and sqlite3 .backup"]
    Manifests["Manifest Exports: Packages, Units, Containers, Perms, SHA256SUMS"]
    Staging["Local Staging Area (mode 0700)"]
    Backup["atlas-backup.sh (restic backup, forget --prune, check)"]
    SFTP["Off-Site Restic Repo over SFTP (<YOUR_BACKUP_USER>@<YOUR_BACKUP_HOST>)"]
    Alert["Discord Webhook (ERR / EXIT Traps)"]
    Verify["verify-restore.sh (Non-Destructive Restore to /tmp/restore-test)"]
    Audit["Checksum and Permission Audit (SHA-256, 0600 Secrets, No SUID/World-Write)"]

    Host --> Hooks
    Host --> Manifests
    Hooks --> Staging
    Manifests --> Staging
    Host --> Backup
    Staging --> Backup
    Backup -->|"Encrypted SSH/SFTP"| SFTP
    Backup -->|"OK / FAIL"| Alert
    SFTP --> Verify
    Verify --> Audit
```

## Security & Reliability Controls

| Control Domain | Threat / Failure Mode Mitigated | Implementation | Verification / Evidence |
| :--- | :--- | :--- | :--- |
| **Database consistency** | Torn or corrupted live MongoDB / SQLite snapshots | Pre-backup `mongodump --archive --gzip` and WAL-safe `sqlite3 .backup` + `PRAGMA integrity_check;`; raw DB paths and `-wal`/`-shm` files excluded in [configs/restic-excludes.example.txt](configs/restic-excludes.example.txt) | Staged dump checksums in `manifests/SHA256SUMS` |
| **Transport & encryption** | Data interception or compromise of remote backup host | Client-side encrypted Restic repository pushed over SSH/SFTP (`sftp:<YOUR_BACKUP_USER>@<YOUR_BACKUP_HOST>:/<YOUR_REPO_PATH>`) using a root-only password file (`0600`) | Repository access requires offline break-glass passphrase |
| **Retention & hygiene** | Runaway storage growth or missing rollback points | `restic forget --prune` with `--keep-daily 7 --keep-weekly 4 --keep-monthly 6 --keep-yearly 2` and explicit exclude rules | Enforced by [tests/test_policy.py](tests/test_policy.py) |
| **Integrity & silent failure** | Repository bit-rot or unnoticed cron/timer failures | Post-backup `restic check --read-data-subset 5%`, `flock` overlap prevention, and `ERR`/`EXIT` traps sending Discord webhook status notifications | Alert history + `journalctl -u atlas-backup` |
| **Non-destructive restore** | Production overwrite during recovery drills | [scripts/verify-restore.sh](scripts/verify-restore.sh) enforces targets strictly under `/tmp/restore-test`, rejects `..` traversal/symlinks, and auto-cleans temp dirs | Drill exit code `0` + dry-run / safety checks |
| **Permission preservation** | Overly permissive restored secrets or privilege drift | `umask 077`, env-file mode gate (rejects world-accessible files), and restore audit for world-writable, SUID/SGID, loose `0600` secret modes, and `permissions-manifest.tsv` | `Permission audit passed with 0 findings.` |
| **Least-privilege execution** | Post-exploit blast radius of backup service | Hardened [configs/atlas-backup.service.example](configs/atlas-backup.service.example) (`NoNewPrivileges`, `ProtectSystem=strict`, `PrivateTmp`, `RestrictSUIDSGID`, `LockPersonality`) | Unit review + `systemd-analyze security` |
| **Public-repo sanitization** | Accidental leak of IPs, tailnets, webhooks, or secrets | Placeholder-only templates, `.gitignore` rules for `.env`/`.restic-password`, and automated CI scans | [tests/test_policy.py](tests/test_policy.py) + Trivy `secret` scan |
| **CI quality gates** | Shell bugs, policy drift, or vulnerable configs | [.github/workflows/ci.yml](.github/workflows/ci.yml) runs `shellcheck`, `pytest`, and `aquasecurity/trivy-action@v0.36.0` (`secret,vuln,misconfig`) | GitHub Actions workflow status |

## Repository Layout

| Path | Purpose |
| :--- | :--- |
| [scripts/atlas-backup.sh](scripts/atlas-backup.sh) | Backup orchestrator: pre-backup hooks, manifests, `restic backup`/`forget`/`check`, Discord webhook traps |
| [scripts/verify-restore.sh](scripts/verify-restore.sh) | Non-destructive restore verification strictly inside `/tmp/restore-test` with checksum and permission audits |
| [configs/atlas-backup.env.example](configs/atlas-backup.env.example) | Sanitized environment configuration template (install as mode `0600`) |
| [configs/restic-excludes.example.txt](configs/restic-excludes.example.txt) | Example Restic exclude patterns |
| [configs/atlas-backup.service.example](configs/atlas-backup.service.example) | Hardened `systemd` oneshot service unit |
| [configs/atlas-backup.timer.example](configs/atlas-backup.timer.example) | Daily `systemd` timer with randomized delay and `Persistent=true` |
| [docs/restore-runbook.md](docs/restore-runbook.md) | Step-by-step recovery runbook (drill, single-file, DB, and fresh-host rebuild) |
| [docs/3-2-1-1-0-matrix.md](docs/3-2-1-1-0-matrix.md) | 3-2-1-1-0 strategy, example RPO/RTO targets, and failure-mode resilience matrix |
| [tests/test_policy.py](tests/test_policy.py) | `pytest` checks for excludes, retention flags, script safety, and placeholder hygiene |
| [.github/workflows/ci.yml](.github/workflows/ci.yml) | CI pipeline (`shellcheck`, `pytest`, `trivy fs`) |

## Quick Start

1. **Install configuration templates with strict permissions:**

   ```bash
   sudo install -d -m 0700 /etc/atlas-restic-dr
   sudo install -m 0600 configs/atlas-backup.env.example /etc/atlas-restic-dr/atlas-backup.env
   sudo install -m 0644 configs/restic-excludes.example.txt /etc/atlas-restic-dr/restic-excludes.txt
   sudo install -m 0600 /dev/null /etc/atlas-restic-dr/restic-password
   ```

2. **Configure runtime values in `/etc/atlas-restic-dr/atlas-backup.env`:**

   Replace every `<YOUR_...>` placeholder. For Restic-over-SFTP, set:

   ```bash
   RESTIC_REPOSITORY=sftp:<YOUR_BACKUP_USER>@<YOUR_BACKUP_HOST>:/<YOUR_REPO_PATH>
   RESTIC_PASSWORD_FILE=/etc/atlas-restic-dr/restic-password
   ```

   Populate `/etc/atlas-restic-dr/restic-password` from your offline password manager and store a break-glass copy off-host.

3. **Initialize the repository (first time only):**

   ```bash
   set -a && source /etc/atlas-restic-dr/atlas-backup.env && set +a
   restic init
   ```

4. **Run safe dry-runs before enabling automation:**

   ```bash
   ATLAS_DRY_RUN=1 ./scripts/atlas-backup.sh
   ./scripts/verify-restore.sh --dry-run
   ```

5. **Install scripts and enable the daily `systemd` timer:**

   ```bash
   sudo install -m 0755 scripts/atlas-backup.sh /usr/local/bin/atlas-backup.sh
   sudo install -m 0755 scripts/verify-restore.sh /usr/local/bin/verify-restore.sh
   sudo install -m 0644 configs/atlas-backup.service.example /etc/systemd/system/atlas-backup.service
   sudo install -m 0644 configs/atlas-backup.timer.example /etc/systemd/system/atlas-backup.timer
   sudo systemctl daemon-reload
   sudo systemctl enable --now atlas-backup.timer
   systemctl list-timers atlas-backup.timer
   ```

## Verification Commands

### Static Analysis, Policy Tests & Security Scanning

```bash
bash -n scripts/atlas-backup.sh scripts/verify-restore.sh
shellcheck -S warning scripts/*.sh
pytest -v
trivy fs --scanners secret,vuln,misconfig --severity CRITICAL,HIGH --exit-code 1 .
```

### Operational Restore & Safety Checks

```bash
# Confirm unsafe restore targets are rejected
./scripts/verify-restore.sh --target /etc --dry-run

# Run a non-destructive restore drill against the latest snapshot
sudo ./scripts/verify-restore.sh --snapshot latest --tag atlas-backup

# Keep restored contents under /tmp/restore-test for manual inspection
sudo ./scripts/verify-restore.sh --snapshot latest --keep

# Check recent backup service logs
sudo journalctl -u atlas-backup.service -n 50 --no-pager
```

## Documentation

- [docs/restore-runbook.md](docs/restore-runbook.md) — recovery procedures for routine drills, single-file restores, MongoDB/SQLite restores, and bare-metal rebuilds.
- [docs/3-2-1-1-0-matrix.md](docs/3-2-1-1-0-matrix.md) — 3-2-1-1-0 compliance mapping, RPO/RTO examples, retention defaults, and failure-mode resilience matrix.
