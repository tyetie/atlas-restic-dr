# 3-2-1-1-0 Backup & Recovery Matrix — `atlas-restic-dr`

This document maps `atlas-restic-dr` to the **3-2-1-1-0** disaster-recovery
rule using strictly sanitized placeholders. Customize the targets, regions, and
retention windows for your environment.

## Architecture Overview

```mermaid
flowchart LR
    Primary["Primary Host (atlas-host.example)\nLive Data + Databases"] --> Staging["Local Staging Area\n(Dumps + Manifests, mode 0700)"]
    Staging --> Restic["atlas-backup.sh\n(restic backup / forget / check)"]
    Restic --> Offsite["Off-Site Object Storage\n(<YOUR_BUCKET_NAME> @ <YOUR_STORAGE_DOMAIN>)\nImmutable Retention Lock"]
    Vault["Offline Recovery Vault\n(Restic Password + Break-Glass Keys)"] -.-> Verify
    Offsite --> Verify["verify-restore.sh\n(/tmp/restore-test + Perms Audit)"]
    Verify --> Alert["Discord Webhook Alert\n(OK / FAIL Traps)"]
```

## 3-2-1-1-0 Compliance Matrix

| Rule | Meaning | Implementation in `atlas-restic-dr` | Owner / Evidence |
| :--- | :--- | :--- | :--- |
| **3** | At least 3 copies of data | (1) Live production data on `atlas-host.example`, (2) consistent local staging dumps (`dumps/` + `manifests/`), (3) encrypted restic snapshots in `<YOUR_BUCKET_NAME>` | Automated daily via `atlas-backup.timer` |
| **2** | 2 distinct media/storage tiers | Local host block storage (SSD/NVMe) + remote S3-compatible object storage (`s3:https://s3.<YOUR_REGION>.<YOUR_STORAGE_DOMAIN>/<YOUR_BUCKET_NAME>`) | Distinct failure domains & credentials |
| **1** | 1 off-site copy | Remote object storage located in a separate geographic region (`<YOUR_REGION>`) or independent provider account | Verified by `restic snapshots` from recovery host |
| **1** | 1 immutable or air-gapped copy | Enable provider-side Object Lock / retention lock (WORM) on `<YOUR_BUCKET_NAME>` with append-only upload keys, **plus** an offline copy of `restic-password` and break-glass keys in a separate vault | Note: disable/coordinate `--prune` if bucket lock forbids deletion during retention window |
| **0** | 0 unverified backups / errors | Post-backup `restic check --read-data-subset 5%`, `SHA256SUMS` manifest verification, scheduled `verify-restore.sh` drills into `/tmp/restore-test`, and Discord `ERR`/`EXIT` webhook alerts | CI checks + drill logs + alert history |

> [!NOTE]
> When using strict WORM Object Lock on your off-site bucket, use a separate
> non-locked repository or adjust retention lock windows so `restic forget --prune`
> does not fail trying to delete locked pack files.

## Example RPO / RTO Targets

Replace these example targets with values agreed for your workloads:

| Tier / Workload | Example RPO | Example RTO | Notes |
| :--- | :--- | :--- | :--- |
| Application configs & manifests | 24 hours | 1 hour | Daily timer + `manifest-meta.json` |
| MongoDB databases | 24 hours | 2 hours | Pre-backup `mongodump --archive --gzip` |
| SQLite databases | 24 hours | 1 hour | WAL-safe `sqlite3 .backup` + `PRAGMA integrity_check` |
| Full host rebuild | 24 hours | 4 hours | Fresh OS + manifests + restore runbook |

## Retention Policy (Default Example)

Configured via `ATLAS_KEEP_*` in `configs/atlas-backup.env.example` and enforced
by `restic forget --prune`:

| Flag | Default | Purpose |
| :--- | :--- | :--- |
| `--keep-daily` | `7` | Fast rollback for recent operational mistakes |
| `--keep-weekly` | `4` | Month-span recovery window |
| `--keep-monthly` | `6` | Detect delayed corruption or silent data loss |
| `--keep-yearly` | `2` | Long-term audit and historical recovery |

## Failure-Mode Resilience Matrix

| Failure Mode | Primary Mitigation | Secondary / Verification |
| :--- | :--- | :--- |
| Primary disk failure | Off-site encrypted restic repository | Fresh-host rebuild via `docs/restore-runbook.md` |
| Accidental file deletion | Daily/weekly/monthly snapshots | Non-destructive restore to `/tmp/restore-test` |
| Ransomware / compromised host | Off-site Object Lock + least-privilege upload creds | Offline restic password & recovery keys |
| Live database tearing / corruption | `mongodump` & `sqlite3 .backup` (raw DB dirs excluded) | `PRAGMA integrity_check` + dump checksums |
| Silent backup job failure | `ERR`/`EXIT` traps sending Discord webhook alerts | `systemd` journal + `Persistent=true` timer |
| Bit-rot in backup repository | `restic check --read-data-subset 5%` | Periodic full `restic check --read-data` |
| Permission regression on restore | `permissions-manifest.tsv` + `verify-restore.sh` audit | Fails on world-writable, SUID/SGID, or loose secret modes |

## Operational Cadence

| Frequency | Action | Tool / Reference |
| :--- | :--- | :--- |
| Daily | Automated backup, forget/prune, 5% subset check, alert | `atlas-backup.timer` / `scripts/atlas-backup.sh` |
| Weekly | Review backup success alerts & journal warnings | Discord webhook channel / `journalctl -u atlas-backup` |
| Monthly | Run non-destructive restore drill & inspect permissions | `scripts/verify-restore.sh --snapshot latest` |
| Quarterly | Full `restic check --read-data` + break-glass credential check | Offline vault + `docs/restore-runbook.md` |
