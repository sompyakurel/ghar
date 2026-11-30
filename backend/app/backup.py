"""
Nightly database backup to S3 (added 2026-11-12, audit follow-up).

Why: every account, child profile, score, friend game and Ask Bhunte
log lives in ONE SQLite file on ONE Fly volume. If that volume ever
corrupts, everything is gone. This module keeps timestamped copies of
the database in the same S3 bucket that hosts the website, under a
"backups/" prefix — a different service, so one failure can't take
both.

How it runs: the Fly app sleeps when idle, so there is no reliable
clock here. A background thread wakes every hour and, if the last
successful backup is more than 23 hours old, takes a fresh one. In
practice a backup lands on the first visit of each new day. That is
near enough to nightly for this app's scale, and it costs nothing
beyond a few S3 requests (the free tier absorbs them many times over).

Configuration (Fly secrets — the backup silently does nothing until
BOTH are set, so deploying this file before the secrets exist is
safe):
  AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY  — the same AWS keys used
                                              for website deploys.
  BACKUP_S3_BUCKET  (default "ghar-web-sompyakurel")
  BACKUP_S3_REGION  (default "us-east-2")
  BACKUP_S3_PREFIX  (default "backups/")
  BACKUP_KEEP       (default 14 — older copies are deleted)

The snapshot uses SQLite's own backup API (a consistent copy even
while the app is writing). Requests to S3 are signed with a small
hand-rolled AWS Signature Version 4 signer (verified against AWS's
published test vector) so the backend needs no new dependencies.
A backup failure must never disturb the app: everything here catches
its own exceptions and only prints to the log.
"""
import hashlib
import hmac
import os
import sqlite3
import threading
import time
import urllib.request
import urllib.error
import xml.etree.ElementTree as ET
from datetime import datetime, timezone
from pathlib import Path

from .accounts import DB_PATH

BUCKET = os.environ.get("BACKUP_S3_BUCKET", "ghar-web-sompyakurel")
REGION = os.environ.get("BACKUP_S3_REGION", "us-east-2")
PREFIX = os.environ.get("BACKUP_S3_PREFIX", "backups/")
KEEP = int(os.environ.get("BACKUP_KEEP", "14"))
MIN_INTERVAL = 23 * 3600


# ---------------------------------------------------------------------------
# AWS Signature Version 4 (small, general signer)
# ---------------------------------------------------------------------------

def _sign(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def _signing_key(secret: str, date_stamp: str, region: str, service: str) -> bytes:
    k = _sign(("AWS4" + secret).encode("utf-8"), date_stamp)
    k = _sign(k, region)
    k = _sign(k, service)
    k = _sign(k, "aws4_request")
    return k


def sigv4_headers(method: str, host: str, path: str, query: str,
                  body: bytes, region: str, service: str,
                  access_key: str, secret_key: str, when: datetime,
                  extra_headers: dict | None = None) -> dict:
    """Return the headers (incl. Authorization) for a SigV4-signed request."""
    amz_date = when.strftime("%Y%m%dT%H%M%SZ")
    date_stamp = when.strftime("%Y%m%d")
    payload_hash = hashlib.sha256(body).hexdigest()
    headers = {"host": host, "x-amz-date": amz_date}
    if service == "s3":
        headers["x-amz-content-sha256"] = payload_hash
    if extra_headers:
        headers.update(extra_headers)
    signed_names = sorted(headers.keys())
    canonical_headers = "".join(f"{n}:{headers[n].strip()}\n" for n in signed_names)
    canonical_request = "\n".join([
        method, path, query, canonical_headers, ";".join(signed_names), payload_hash,
    ])
    scope = f"{date_stamp}/{region}/{service}/aws4_request"
    string_to_sign = "\n".join([
        "AWS4-HMAC-SHA256", amz_date, scope,
        hashlib.sha256(canonical_request.encode("utf-8")).hexdigest(),
    ])
    signature = hmac.new(
        _signing_key(secret_key, date_stamp, region, service),
        string_to_sign.encode("utf-8"), hashlib.sha256,
    ).hexdigest()
    out = dict(headers)
    out["Authorization"] = (
        f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, "
        f"SignedHeaders={';'.join(signed_names)}, Signature={signature}"
    )
    return out


# ---------------------------------------------------------------------------
# S3 plumbing
# ---------------------------------------------------------------------------

def _s3_request(method: str, key: str, body: bytes = b"", query: str = "",
                content_type: str | None = None) -> bytes:
    host = f"{BUCKET}.s3.{REGION}.amazonaws.com"
    path = "/" + key
    extra = {"content-type": content_type} if content_type else None
    headers = sigv4_headers(
        method, host, path, query, body, REGION, "s3",
        os.environ["AWS_ACCESS_KEY_ID"], os.environ["AWS_SECRET_ACCESS_KEY"],
        datetime.now(timezone.utc), extra,
    )
    url = f"https://{host}{path}" + (f"?{query}" if query else "")
    req = urllib.request.Request(url, data=body if method != "GET" else None,
                                 method=method, headers=headers)
    req.add_header("User-Agent", "Ghar/1.0")
    with urllib.request.urlopen(req, timeout=60) as resp:
        return resp.read()


def _list_backup_keys() -> list[str]:
    q = f"list-type=2&prefix={urllib.request.quote(PREFIX, safe='')}"
    raw = _s3_request("GET", "", query=q)
    ns = {"s3": "http://s3.amazonaws.com/doc/2006-03-01/"}
    root = ET.fromstring(raw)
    keys = [el.text for el in root.findall("s3:Contents/s3:Key", ns) if el.text]
    return sorted(keys)


def _prune_old() -> None:
    keys = _list_backup_keys()
    for key in keys[:-KEEP] if len(keys) > KEEP else []:
        _s3_request("DELETE", key)


# ---------------------------------------------------------------------------
# The backup itself
# ---------------------------------------------------------------------------

def _last_run_path() -> Path:
    return Path(DB_PATH).parent / "last-backup.txt"


def _last_run() -> float:
    try:
        return float(_last_run_path().read_text().strip())
    except Exception:
        return 0.0


def _snapshot_bytes() -> bytes:
    tmp = Path(DB_PATH).parent / "backup-snapshot.db"
    src = sqlite3.connect(str(DB_PATH))
    try:
        dst = sqlite3.connect(str(tmp))
        try:
            src.backup(dst)
        finally:
            dst.close()
    finally:
        src.close()
    data = tmp.read_bytes()
    try:
        tmp.unlink()
    except OSError:
        pass
    return data


def maybe_backup(force: bool = False) -> str:
    """Take a backup if one is due. Returns a short status string.
    Never raises — a backup problem must not reach the app."""
    try:
        if not os.environ.get("AWS_ACCESS_KEY_ID") or not os.environ.get("AWS_SECRET_ACCESS_KEY"):
            return "skipped: no AWS credentials configured"
        if not force and time.time() - _last_run() < MIN_INTERVAL:
            return "skipped: last backup is less than 23h old"
        stamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
        key = f"{PREFIX}leaderboard-{stamp}.db"
        _s3_request("PUT", key, body=_snapshot_bytes(),
                    content_type="application/octet-stream")
        try:
            _last_run_path().write_text(str(time.time()))
        except OSError:
            pass
        _prune_old()
        return f"uploaded: {key}"
    except Exception as e:  # noqa: BLE001 — deliberately total
        print(f"[backup] failed: {e}")
        return f"failed: {e}"


def _loop() -> None:
    while True:
        status = maybe_backup()
        if not status.startswith("skipped: no AWS"):
            print(f"[backup] {status}")
        time.sleep(3600)


def start_backup_thread() -> None:
    t = threading.Thread(target=_loop, daemon=True, name="ghar-backup")
    t.start()
