"""Policy and hygiene tests for atlas-restic-dr.

Validates:
- Restic exclude patterns cover ephemeral, cache, live DB, and secret paths
- Backup and restore scripts enforce safety flags, retention policies, hooks,
  and non-destructive /tmp/restore-test containment
- Systemd unit/timer templates include hardening and scheduling directives
- CI workflow runs shellcheck, pytest, and trivy fs/secret scans
- All repository files adhere to strict sanitized placeholder hygiene
"""

from __future__ import annotations

import os
import re
import stat
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
EXCLUDES_FILE = REPO_ROOT / "configs" / "restic-excludes.example.txt"
ENV_EXAMPLE_FILE = REPO_ROOT / "configs" / "atlas-backup.env.example"
SERVICE_FILE = REPO_ROOT / "configs" / "atlas-backup.service.example"
TIMER_FILE = REPO_ROOT / "configs" / "atlas-backup.timer.example"
BACKUP_SCRIPT = REPO_ROOT / "scripts" / "atlas-backup.sh"
VERIFY_SCRIPT = REPO_ROOT / "scripts" / "verify-restore.sh"
CI_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "ci.yml"


def _iter_repo_files() -> list[Path]:
    """Return all non-git, non-cache files inside the repository."""
    ignored_dirs = {".git", "__pycache__", ".pytest_cache", ".venv"}
    files: list[Path] = []
    for path in sorted(REPO_ROOT.rglob("*")):
        if not path.is_file():
            continue
        if any(part in ignored_dirs for part in path.relative_to(REPO_ROOT).parts):
            continue
        files.append(path)
    return files


def _read_exclude_patterns() -> list[str]:
    lines = EXCLUDES_FILE.read_text(encoding="utf-8").splitlines()
    return [
        line.strip()
        for line in lines
        if line.strip() and not line.strip().startswith("#")
    ]


def test_required_files_exist() -> None:
    required = [
        EXCLUDES_FILE,
        ENV_EXAMPLE_FILE,
        SERVICE_FILE,
        TIMER_FILE,
        BACKUP_SCRIPT,
        VERIFY_SCRIPT,
        REPO_ROOT / "docs" / "restore-runbook.md",
        REPO_ROOT / "docs" / "3-2-1-1-0-matrix.md",
        CI_WORKFLOW,
    ]
    missing = [str(p.relative_to(REPO_ROOT)) for p in required if not p.is_file()]
    assert not missing, f"Missing required repo files: {missing}"


def test_exclude_patterns_cover_critical_paths() -> None:
    patterns = _read_exclude_patterns()
    assert patterns, "Exclude file must contain non-comment patterns"

    required_patterns = {
        "/proc",
        "/sys",
        "/dev",
        "/tmp",
        "/tmp/restore-test/**",
        "**/.cache/**",
        "**/__pycache__/**",
        "**/.restic-password",
        "/var/lib/mongodb/**",
        "**/*.db-wal",
        "**/*.db-shm",
        "**/*.sqlite-wal",
        "**/*.sqlite-shm",
        "**/node_modules/**",
        "**/.venv/**",
    }
    missing = sorted(required_patterns - set(patterns))
    assert not missing, f"Missing critical exclude patterns: {missing}"


def test_exclude_patterns_have_no_duplicates_or_malformed_globs() -> None:
    patterns = _read_exclude_patterns()
    seen: set[str] = set()
    duplicates: list[str] = []
    for pattern in patterns:
        if pattern in seen:
            duplicates.append(pattern)
        seen.add(pattern)
        assert "***" not in pattern, f"Malformed glob '***' in pattern: {pattern}"
        assert "\t" not in pattern, f"Unexpected tab in exclude pattern: {pattern}"

    assert not duplicates, f"Duplicate exclude patterns found: {duplicates}"


def test_backup_script_executable_and_hardened() -> None:
    mode = os.stat(BACKUP_SCRIPT).st_mode
    assert mode & stat.S_IXUSR, "atlas-backup.sh must be executable"

    text = BACKUP_SCRIPT.read_text(encoding="utf-8")
    assert text.startswith("#!/usr/bin/env bash\n")
    assert "set -Eeuo pipefail" in text
    assert "umask 077" in text


def test_backup_script_retention_flags_and_restic_ops() -> None:
    text = BACKUP_SCRIPT.read_text(encoding="utf-8")

    required_tokens = [
        "restic",
        "--tag",
        "--host",
        "--exclude-file",
        "--keep-daily",
        "--keep-weekly",
        "--keep-monthly",
        "--keep-yearly",
        "--prune",
        "--read-data-subset",
        "run_restic_backup",
        "run_restic_forget",
        "run_restic_check",
    ]
    missing = [tok for tok in required_tokens if tok not in text]
    assert not missing, f"atlas-backup.sh missing required restic/retention tokens: {missing}"

    env_text = ENV_EXAMPLE_FILE.read_text(encoding="utf-8")
    for key in ("ATLAS_KEEP_DAILY", "ATLAS_KEEP_WEEKLY", "ATLAS_KEEP_MONTHLY", "ATLAS_KEEP_YEARLY"):
        match = re.search(rf"^{key}=(\d+)$", env_text, flags=re.MULTILINE)
        assert match is not None, f"{key} must be set to a positive integer in env example"
        assert int(match.group(1)) > 0, f"{key} must be > 0"


def test_backup_script_hooks_manifests_and_traps() -> None:
    text = BACKUP_SCRIPT.read_text(encoding="utf-8")

    for snippet in (
        "mongodump",
        "sqlite3",
        "PRAGMA integrity_check;",
        "export_manifests",
        "SHA256SUMS",
        "permissions-manifest.tsv",
        "trap on_err ERR",
        "trap on_exit EXIT",
        "send_discord_notification",
    ):
        assert snippet in text, f"atlas-backup.sh missing expected hook/trap logic: {snippet}"


def test_verify_restore_script_safety_and_permission_checks() -> None:
    mode = os.stat(VERIFY_SCRIPT).st_mode
    assert mode & stat.S_IXUSR, "verify-restore.sh must be executable"

    text = VERIFY_SCRIPT.read_text(encoding="utf-8")
    assert text.startswith("#!/usr/bin/env bash\n")
    assert "set -Eeuo pipefail" in text
    assert 'ALLOWED_BASE="/tmp/restore-test"' in text
    assert "validate_safe_target" in text
    assert "sha256sum -c" in text
    assert "-perm -0002" in text
    assert "-perm /6000" in text
    assert "permissions-manifest.tsv" in text


def test_systemd_units_hardened_and_scheduled() -> None:
    svc = SERVICE_FILE.read_text(encoding="utf-8")
    for line in (
        "[Unit]",
        "[Service]",
        "Type=oneshot",
        "EnvironmentFile=/etc/atlas-restic-dr/atlas-backup.env",
        "ExecStart=/usr/local/bin/atlas-backup.sh",
        "NoNewPrivileges=true",
        "ProtectSystem=strict",
        "PrivateTmp=true",
    ):
        assert line in svc, f"atlas-backup.service.example missing: {line}"

    tmr = TIMER_FILE.read_text(encoding="utf-8")
    for line in (
        "[Unit]",
        "[Timer]",
        "OnCalendar=",
        "Persistent=true",
        "Unit=atlas-backup.service",
        "[Install]",
    ):
        assert line in tmr, f"atlas-backup.timer.example missing: {line}"


def test_ci_workflow_runs_required_checks() -> None:
    text = CI_WORKFLOW.read_text(encoding="utf-8")
    assert "shellcheck" in text
    assert "pytest" in text
    assert "trivy" in text
    assert "secret" in text


def test_no_secret_files_committed() -> None:
    forbidden_names = {".env", ".restic-password"}
    found = [
        str(p.relative_to(REPO_ROOT))
        for p in _iter_repo_files()
        if p.name in forbidden_names
    ]
    assert not found, f"Secret files must not exist in repository: {found}"


def test_placeholder_hygiene_no_real_ips_tailnets_webhooks_or_tokens() -> None:
    # Assemble sensitive token regexes dynamically so this test file does not
    # trigger external secret scanners.
    ipv4_re = re.compile(r"\b(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}\b")
    tailnet_re = re.compile(r"\b[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.ts\.net\b", re.IGNORECASE)
    discord_webhook_re = re.compile(
        r"https://(?:ptb\.|canary\.)?discord(?:app)?\.com/api/webhooks/\d+/[A-Za-z0-9_-]+"
    )
    aws_key_re = re.compile(r"\b" + "AKIA" + r"[0-9A-Z]{16}\b")
    gh_token_re = re.compile(r"\b" + r"gh[pousr]_" + r"[A-Za-z0-9]{20,}\b")
    slack_token_re = re.compile(r"\b" + r"xox[baprs]-" + r"[A-Za-z0-9-]{10,}\b")
    priv_key_re = re.compile("BEGIN (?:RSA |EC |OPENSSH |DSA )?PRIVATE" + " KEY")

    checks = [
        ("IPv4 address", ipv4_re),
        ("Tailscale .ts.net hostname", tailnet_re),
        ("Discord webhook URL with numeric ID", discord_webhook_re),
        ("AWS access key ID", aws_key_re),
        ("GitHub token", gh_token_re),
        ("Slack token", slack_token_re),
        ("Private key header", priv_key_re),
    ]

    violations: list[str] = []
    for path in _iter_repo_files():
        rel = str(path.relative_to(REPO_ROOT))
        if path == Path(__file__).resolve():
            continue
        content = path.read_text(encoding="utf-8")
        for label, pattern in checks:
            for match in pattern.finditer(content):
                violations.append(f"{rel}: found {label} -> {match.group(0)}")

    assert not violations, "Placeholder hygiene violations detected:\n" + "\n".join(violations)
