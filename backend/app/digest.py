"""Weekly parent digest email (added 2026-11-17, Som's pick #2).

What it is: every Sunday morning, a parent who OPTED IN on the
dashboard gets one email summarising what their children learned in
the week just finished (the 7 Eastern days ending Saturday): XP,
lessons finished and practised, quiz results, games, missions, map
places, Bhunte questions and the current streak. The numbers come
from the same child_day_activity() helper the dashboard's Today
strip and Bhunte's recap use, so the email can never disagree with
what the parent sees on the site.

Consent and privacy rules (matching the website privacy policy):
  - Strictly opt-in: parents.digest_opt_in defaults to 0 and is only
    ever set by the signed-in parent on the dashboard.
  - The email goes only to the account's own email address and covers
    only that parent's own children.
  - Every email carries a one-click unsubscribe link. The link's
    token is stored ONLY as a SHA-256 hash (the magic-link pattern);
    a fresh token is minted for each send, so the newest email's
    link is the one that works.
  - Families with no recorded activity in the week get NO email —
    a "nothing happened" message helps nobody.
  - Account deletion removes the parent's digest rows with
    everything else (accounts.delete_account).

How it runs: like the nightly backup, there is no reliable clock on
a small Fly app, so a background thread wakes every hour. On Sunday
from 09:00 Eastern (with a Monday catch-up if the app was down) it
works through the opted-in parents who have no digest_log row for
the week yet. digest_log is the idempotency ledger: a row is
written only after a successful send ('sent') or a deliberate skip
('skipped'), so a crash or a provider error simply retries on the
next hourly wake and nobody is emailed twice.

Configuration: uses the same RESEND_API_KEY / RESEND_FROM as the
sign-in email (Fly secrets, already set). API_ORIGIN (default the
live Fly URL) is where unsubscribe links point.
"""

import hashlib
import hmac
import html
import json
import os
import secrets
import sqlite3
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta

from fastapi import APIRouter, Request
from fastapi.responses import HTMLResponse
from pydantic import BaseModel

from .accounts import (
    RESEND_API_KEY,
    RESEND_FROM,
    _db,
    _parent_from_session,
    _today_eastern,
    child_day_activity,
)

router = APIRouter(prefix="/accounts", tags=["digest"])

API_ORIGIN = os.environ.get(
    "API_ORIGIN", "https://backend-patient-wave-3724.fly.dev"
).rstrip("/")

try:
    from zoneinfo import ZoneInfo

    _EASTERN = ZoneInfo("America/New_York")
except Exception:  # minimal image without tzdata — fall back to UTC
    from datetime import timezone as _tz

    _EASTERN = _tz.utc


# ---------------------------------------------------------------------------
# Schema (own tables + the two parents columns, migrated like the
# Stripe unlock columns in accounts.py)
# ---------------------------------------------------------------------------

def _ensure_schema(conn: sqlite3.Connection) -> None:
    conn.execute(
        """CREATE TABLE IF NOT EXISTS digest_log (
               parent_id TEXT NOT NULL,
               week_key TEXT NOT NULL,
               status TEXT NOT NULL,
               at REAL NOT NULL,
               PRIMARY KEY (parent_id, week_key))"""
    )
    pcols = [r["name"] for r in conn.execute("PRAGMA table_info(parents)").fetchall()]
    if "digest_opt_in" not in pcols:
        conn.execute(
            "ALTER TABLE parents ADD COLUMN digest_opt_in INTEGER NOT NULL DEFAULT 0"
        )
    if "digest_token_hash" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN digest_token_hash TEXT")


def _hash_token(raw: str) -> str:
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


# ---------------------------------------------------------------------------
# Week math (Eastern). The digest for week_key W — a Sunday — covers
# the 7 days W-7 .. W-1, the week that ended the day before.
# ---------------------------------------------------------------------------

def _week_key_for(now_et: datetime) -> str:
    """The Sunday (Eastern) whose digest is currently due: today if
    today is Sunday, else the Sunday just past."""
    days_since_sunday = (now_et.weekday() + 1) % 7
    return (now_et - timedelta(days=days_since_sunday)).strftime("%Y-%m-%d")


def _due_week(now_et: datetime) -> str | None:
    """The week_key a send pass should process right now, or None.
    Sunday from 09:00 Eastern is the send window; Monday is a
    catch-up day in case the app was down on Sunday."""
    if now_et.weekday() == 6:  # Sunday
        if now_et.hour >= 9:
            return _week_key_for(now_et)
        return None
    if now_et.weekday() == 0:  # Monday catch-up
        return _week_key_for(now_et)
    return None


def _coverage_days(week_key: str) -> list[str]:
    sunday = datetime.strptime(week_key, "%Y-%m-%d")
    return [
        (sunday - timedelta(days=n)).strftime("%Y-%m-%d") for n in range(7, 0, -1)
    ]


# ---------------------------------------------------------------------------
# Aggregation — one family's week, from the same helper the dashboard
# and Bhunte's recap read.
# ---------------------------------------------------------------------------

def _family_week(conn: sqlite3.Connection, parent_id: str, week_key: str) -> list[dict]:
    days = _coverage_days(week_key)
    kids = conn.execute(
        "SELECT id, name FROM children WHERE parent_id = ? ORDER BY created_at",
        (parent_id,),
    ).fetchall()
    out = []
    for kid in kids:
        agg = {
            "name": kid["name"],
            "xp": 0,
            "decks_completed": [],
            "decks_practiced": 0,
            "games": 0,
            "quiz_correct": 0,
            "quiz_attempted": 0,
            "missions": 0,
            "places": 0,
            "asks": 0,
            "streak": 0,
            "active": False,
        }
        for day in days:
            a = child_day_activity(conn, kid["id"], day)
            agg["xp"] += a["xp_gained"]
            for d in a["decks_completed"]:
                if d not in agg["decks_completed"]:
                    agg["decks_completed"].append(d)
            agg["decks_practiced"] += len(a["decks_practiced"])
            agg["games"] += len(a["games"])
            agg["quiz_correct"] += a["quiz_correct"]
            agg["quiz_attempted"] += a["quiz_attempted"]
            agg["missions"] += len(a["missions_done"])
            agg["places"] += len(a["map_places_found"])
            agg["asks"] += a["ask_count"]
            agg["streak"] = a["streak_count"]
        agg["active"] = bool(
            agg["xp"] or agg["decks_completed"] or agg["decks_practiced"]
            or agg["games"] or agg["quiz_attempted"] or agg["missions"]
            or agg["places"] or agg["asks"]
        )
        out.append(agg)
    return out


def _deck_titles() -> dict:
    """deck_id -> title, from the raw pack (the same map Bhunte's
    recap builds in ask._recap_prompt)."""
    try:
        from .ask import _pack_raw

        raw = _pack_raw()
        return {d.get("id"): d.get("title") for d in raw.get("decks", [])}
    except Exception:
        return {}


# ---------------------------------------------------------------------------
# Email rendering + sending
# ---------------------------------------------------------------------------

def _render(kids: list[dict], unsub_url: str) -> tuple[str, str, str]:
    titles = _deck_titles()
    total_xp = sum(k["xp"] for k in kids)
    if total_xp:
        subject = f"Your Ghar week — {total_xp} XP earned"
    else:
        subject = "Your Ghar week — see what your children explored"

    text_blocks = []
    html_blocks = []
    for k in kids:
        if not k["active"]:
            continue
        lines = []
        if k["xp"]:
            lines.append(f"⭐ {k['xp']} XP earned")
        if k["streak"]:
            lines.append(f"🔥 On a {k['streak']}-day streak")
        if k["decks_completed"]:
            names = ", ".join(titles.get(d, d) for d in k["decks_completed"])
            lines.append(f"📚 Finished: {names}")
        if k["decks_practiced"]:
            lines.append(f"✏️ Practised {k['decks_practiced']} lesson(s)")
        if k["quiz_attempted"]:
            lines.append(f"❓ Quiz: {k['quiz_correct']} of {k['quiz_attempted']} right")
        if k["games"]:
            lines.append(f"🎮 Played {k['games']} game round(s)")
        if k["missions"]:
            lines.append(f"🎯 Finished {k['missions']} mission(s)")
        if k["places"]:
            lines.append(f"🗺️ Found {k['places']} new place(s) on Danfe's map")
        if k["asks"]:
            lines.append(f"🐶 Asked Bhunte {k['asks']} question(s)")
        text_blocks.append(f"{k['name']}\n" + "\n".join("  " + ln for ln in lines))
        items = "".join(f"<li>{html.escape(ln)}</li>" for ln in lines)
        html_blocks.append(
            f"<h3 style=\"margin:16px 0 6px;\">{html.escape(k['name'])}</h3>"
            f"<ul style=\"margin:0; padding-left:20px;\">{items}</ul>"
        )

    text = (
        "Here's what your children learned on Ghar this week.\n\n"
        + "\n\n".join(text_blocks)
        + "\n\nSee the full picture any time on your parent dashboard:\n"
        "https://gharlearn.com/dashboard.html\n\n"
        "You're receiving this because you turned on the weekly summary "
        "in your Ghar parent dashboard. It covers only your own children.\n"
        f"Turn it off: {unsub_url}\n"
    )
    body_html = (
        "<p>Here's what your children learned on Ghar this week.</p>"
        + "".join(html_blocks)
        + "<p style=\"margin-top:16px;\">See the full picture any time on "
        "<a href=\"https://gharlearn.com/dashboard.html\">your parent dashboard</a>.</p>"
        "<p style=\"font-size:13px; color:#666;\">You're receiving this "
        "because you turned on the weekly summary in your Ghar parent "
        "dashboard. It covers only your own children. "
        f"<a href=\"{html.escape(unsub_url)}\">Turn it off</a></p>"
    )
    return subject, text, body_html


def _send_email(email: str, subject: str, text: str, body_html: str) -> bool:
    """Send via Resend, mirroring accounts._send_magic_link_email —
    but returns False instead of raising: a background thread must
    never take the app down over an email."""
    if not RESEND_API_KEY:
        print("[digest] no RESEND_API_KEY — cannot send")
        return False
    payload = json.dumps({
        "from": RESEND_FROM,
        "to": [email],
        "subject": subject,
        "html": body_html,
        "text": text,
    }).encode("utf-8")
    req = urllib.request.Request(
        "https://api.resend.com/emails",
        data=payload,
        headers={
            "Authorization": f"Bearer {RESEND_API_KEY}",
            "Content-Type": "application/json",
            "User-Agent": "Ghar/1.0",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            resp.read()
        return True
    except Exception as e:  # noqa: BLE001 — reported, retried next wake
        print(f"[digest] resend send failed: {e}")
        return False


# ---------------------------------------------------------------------------
# The send pass (also what the tests drive directly)
# ---------------------------------------------------------------------------

def _run_pass(conn: sqlite3.Connection, week_key: str, send_fn=_send_email) -> dict:
    _ensure_schema(conn)
    parents = conn.execute(
        "SELECT id, email FROM parents WHERE digest_opt_in = 1"
    ).fetchall()
    sent = skipped = failed = 0
    for parent in parents:
        done = conn.execute(
            "SELECT status FROM digest_log WHERE parent_id = ? AND week_key = ?",
            (parent["id"], week_key),
        ).fetchone()
        if done:
            continue
        kids = _family_week(conn, parent["id"], week_key)
        if not any(k["active"] for k in kids):
            conn.execute(
                "INSERT INTO digest_log (parent_id, week_key, status, at) "
                "VALUES (?, ?, 'skipped', ?)",
                (parent["id"], week_key, time.time()),
            )
            conn.commit()
            skipped += 1
            continue
        # Fresh unsubscribe token for this send; only its hash is kept,
        # so the link in the newest email is the one that works.
        raw = secrets.token_urlsafe(24)
        conn.execute(
            "UPDATE parents SET digest_token_hash = ? WHERE id = ?",
            (_hash_token(raw), parent["id"]),
        )
        conn.commit()
        unsub = (
            f"{API_ORIGIN}/accounts/digest-unsubscribe"
            f"?p={parent['id']}&t={raw}"
        )
        subject, text, body_html = _render(kids, unsub)
        if send_fn(parent["email"], subject, text, body_html):
            conn.execute(
                "INSERT INTO digest_log (parent_id, week_key, status, at) "
                "VALUES (?, ?, 'sent', ?)",
                (parent["id"], week_key, time.time()),
            )
            conn.commit()
            sent += 1
        else:
            failed += 1
    return {"sent": sent, "skipped": skipped, "failed": failed}


def _maybe_send() -> str:
    now_et = datetime.now(_EASTERN)
    week_key = _due_week(now_et)
    if not week_key:
        return "skipped: not a send window"
    if not RESEND_API_KEY:
        return "skipped: no RESEND_API_KEY"
    conn = _db()
    try:
        result = _run_pass(conn, week_key)
        return f"week {week_key}: {result}"
    finally:
        conn.close()


def _loop() -> None:
    while True:
        try:
            status = _maybe_send()
            if not status.startswith("skipped: not a send window"):
                print(f"[digest] {status}")
        except Exception as e:  # noqa: BLE001 — never disturb the app
            print(f"[digest] pass failed: {e}")
        time.sleep(3600)


def start_digest_thread() -> None:
    t = threading.Thread(target=_loop, daemon=True, name="ghar-digest")
    t.start()


# ---------------------------------------------------------------------------
# Endpoints: the dashboard toggle + the one-click unsubscribe
# ---------------------------------------------------------------------------

class DigestPrefIn(BaseModel):
    opt_in: bool


@router.post("/digest-pref")
def digest_pref(body: DigestPrefIn, request: Request):
    """The signed-in parent turns the weekly summary on or off.
    Opting in mints the first unsubscribe token (each send mints a
    fresh one); opting out clears it."""
    conn = _db()
    try:
        _ensure_schema(conn)
        parent = _parent_from_session(conn, request)
        if body.opt_in:
            raw = secrets.token_urlsafe(24)
            conn.execute(
                "UPDATE parents SET digest_opt_in = 1, digest_token_hash = ? "
                "WHERE id = ?",
                (_hash_token(raw), parent["id"]),
            )
        else:
            conn.execute(
                "UPDATE parents SET digest_opt_in = 0, digest_token_hash = NULL "
                "WHERE id = ?",
                (parent["id"],),
            )
        conn.commit()
        return {"ok": True, "digest_opt_in": bool(body.opt_in)}
    finally:
        conn.close()


@router.get("/digest-unsubscribe")
def digest_unsubscribe(p: str = "", t: str = ""):
    """One-click unsubscribe from the email itself — no sign-in, the
    token is the credential. A wrong or stale token gets the same
    plain page either way (nothing about the account leaks)."""
    ok = False
    if p and t:
        conn = _db()
        try:
            _ensure_schema(conn)
            row = conn.execute(
                "SELECT digest_token_hash FROM parents WHERE id = ?", (p,)
            ).fetchone()
            if row and row["digest_token_hash"] and hmac.compare_digest(
                row["digest_token_hash"], _hash_token(t)
            ):
                conn.execute(
                    "UPDATE parents SET digest_opt_in = 0, "
                    "digest_token_hash = NULL WHERE id = ?",
                    (p,),
                )
                conn.commit()
                ok = True
        finally:
            conn.close()
    msg = (
        "Done — weekly summary emails are off."
        if ok
        else "That link is no longer valid. You can turn the weekly "
        "summary off any time on your parent dashboard."
    )
    return HTMLResponse(
        "<!doctype html><html><head><meta charset=\"utf-8\">"
        "<title>Ghar — weekly summary</title></head>"
        "<body style=\"font-family: system-ui, sans-serif; text-align: center; "
        "padding: 48px 20px; color: #26221f;\">"
        "<h1>🏠 Ghar</h1>"
        f"<p>{msg}</p>"
        "<p><a href=\"https://gharlearn.com/dashboard.html\">Go to your "
        "parent dashboard</a></p></body></html>"
    )
