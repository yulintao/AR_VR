"""Shared hardening helpers for DeskIsle optional backend services.

Usage:
  export DESKAISLE_API_TOKEN="<long random token>"      # required for non-loopback clients
  export DESKAISLE_ALLOWED_ORIGINS="https://app.example.com"  # optional CORS allowlist
  export DESKAISLE_JOB_TTL=3600                         # seconds, default 1 hour
  export DESKAISLE_MAX_UPLOAD_MB=50                     # upload cap, default 50 MB

The iOS app sends `Authorization: Bearer <token>` when configured; a shared
token is preferred over shipping a secret in the App binary (the app only knows
its own user-issued token, and each user can point at their own server).
"""

from __future__ import annotations

import hmac
import os
import re
import shutil
import threading
import time
from pathlib import Path

SAFE_JOB_ID = re.compile(r"^[0-9a-f]{12}$")


def api_token() -> str:
    return os.environ.get("DESKAISLE_API_TOKEN", "").strip()


def allowed_origins() -> set[str]:
    raw = os.environ.get("DESKAISLE_ALLOWED_ORIGINS", "").strip()
    return {o.strip() for o in raw.split(",") if o.strip()}


def job_ttl() -> int:
    try:
        return max(60, int(os.environ.get("DESKAISLE_JOB_TTL", "3600")))
    except ValueError:
        return 3600


def max_upload_bytes() -> int:
    try:
        mb = max(1, int(os.environ.get("DESKAISLE_MAX_UPLOAD_MB", "50")))
    except ValueError:
        mb = 50
    return mb * 1024 * 1024


def valid_job_id(job_id: str) -> bool:
    return bool(SAFE_JOB_ID.fullmatch(job_id or ""))


def cors_headers(origin: str | None) -> dict[str, str]:
    allowed = allowed_origins()
    if origin and origin in allowed:
        return {
            "Access-Control-Allow-Origin": origin,
            "Vary": "Origin",
            "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
            "Access-Control-Allow-Headers": "Content-Type, Authorization, X-DeskIsle-Token",
        }
    return {}


def authorize(auth_header: str | None, token_header: str | None,
              client_host: str | None) -> tuple[bool, str]:
    """Return (allowed, reason). Loopback-only when no token is configured."""
    expected = api_token()
    supplied = ""
    if auth_header and auth_header.lower().startswith("bearer "):
        supplied = auth_header[7:].strip()
    elif token_header:
        supplied = token_header.strip()
    if expected:
        if supplied and hmac.compare_digest(supplied, expected):
            return True, ""
        return False, "鉴权失败：无效或缺失的 Bearer Token"
    if client_host in ("127.0.0.1", "::1", "localhost", "testclient"):
        return True, ""
    return False, "服务未配置 DESKAISLE_API_TOKEN，仅允许本机回环访问"


def purge_expired_jobs(work: Path, jobs: dict, lock: threading.Lock,
                       ttl: int | None = None) -> int:
    """Delete job directories (including uploaded photos/videos) older than TTL."""
    ttl = ttl or job_ttl()
    now = time.time()
    removed = 0
    with lock:
        stale = [jid for jid, info in jobs.items()
                 if now - float(info.get("updated", info.get("created", now))) > ttl]
        for jid in stale:
            jobs.pop(jid, None)
    if not work.exists():
        return 0
    for entry in work.iterdir():
        if not entry.is_dir() or not valid_job_id(entry.name):
            continue
        try:
            age = now - entry.stat().st_mtime
        except OSError:
            continue
        if age > ttl:
            shutil.rmtree(entry, ignore_errors=True)
            with lock:
                jobs.pop(entry.name, None)
            removed += 1
    return removed


def delete_job(work: Path, jobs: dict, lock: threading.Lock, job_id: str) -> bool:
    """Remove one job's files and in-memory status immediately."""
    if not valid_job_id(job_id):
        return False
    target = work / job_id
    existed = target.exists()
    if existed:
        shutil.rmtree(target, ignore_errors=True)
    with lock:
        existed = jobs.pop(job_id, None) is not None or existed
    return existed
