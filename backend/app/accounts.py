"""
Ghar parent-held accounts — the web's account system.

Parent creates a free account with an email magic link (no passwords),
adds a learner profile per child (name only), and each child's progress
(XP, heard words per deck, quiz free questions) lives on the server.

Design notes for Som:
- Same SQLite file as the leaderboard (DB_PATH env, /data/leaderboard.db
  on Fly via the ghar_data volume). New tables, no new server, no new bill.
- COPPA shape: we hold only the parent's email + each child's name and
  progress. No ads, no tracking. A parent can delete a child (or the
  whole account) and everything for that child goes with it.
- Auth is two tokens, both random and unguessable:
  * Magic link: single-use, 15 minutes, stored as a SHA-256 hash so a
    database leak never yields a usable link.
  * Session: Bearer token, stored in the browser's localStorage. Only
    its SHA-256 hash is stored server-side (since 2026-11-12), so a
    database leak yields no usable session. Lifetime is an IDLE window:
    30 days, slid forward on use, with a hard cap of 180 days from
    sign-in (added 2026-11-12). POST /accounts/sign-out deletes the
    session server-side, so signing out really signs out.
- Email goes through Resend (https://resend.com, free tier). Set the
  RESEND_API_KEY Fly secret and RESEND_FROM (a verified sender address).
  With no key set, request-link FAILS CLOSED (502) — the sign-in link is
  never returned in an API response. (It once was, as a testing
  convenience; the 2026-11-11 audit flagged that as one lost env var
  away from full account takeover, so the branch was deleted.)
- The web origin for magic links: WEB_ORIGIN env, default the live
  CloudFront URL. The link lands on signin.html?token=... which calls
  POST /accounts/verify.
"""
import hashlib
import json
import os
import re
import secrets
import sqlite3
import time
import urllib.request
import urllib.error
import urllib.parse
from pathlib import Path

from typing import Optional

import stripe
from fastapi import APIRouter, HTTPException, Request
from pydantic import BaseModel, Field

from .profanity import is_blocked
from .push import send_push

router = APIRouter(prefix="/accounts", tags=["accounts"])

# Streak reminders (2026-12-04): the once-a-day cron endpoint lives on
# its own router — it is authenticated by a shared secret, not a parent
# session, so it does not belong under /accounts.
admin_router = APIRouter(prefix="/admin", tags=["admin"])

# Same DB file as the leaderboard.
DB_PATH = Path(os.environ.get("DB_PATH", Path(__file__).parent / "data" / "leaderboard.db"))

RESEND_API_KEY = os.environ.get("RESEND_API_KEY", "")
RESEND_FROM = os.environ.get("RESEND_FROM", "onboarding@resend.dev")
WEB_ORIGIN = os.environ.get("WEB_ORIGIN", "https://d2ie4a5rdlljd6.cloudfront.net")

# Stripe one-time unlock ($9.99 family). Keys come from Fly secrets —
# never hardcode them. STRIPE_SECRET_KEY is the secret key (sk_test_...
# in test mode, sk_live_... in live mode). The webhook secret lives in
# the stripe_pay module (STRIPE_WEBHOOK_SECRET). With no key set,
# checkout returns 503 so a missing key is a clear error, not a crash.
# Read at request time (not import time) so keys can rotate / be set
# after the process starts without a restart.
def _stripe_secret_key() -> str:
    return os.environ.get("STRIPE_SECRET_KEY", "")


STRIPE_PRICE_CENTS = 999  # $9.99 one-time, USD
STRIPE_PRODUCT_NAME = "Ghar \u2014 Unlock Everything (Family)"
# Sign in with Google: the OAuth client id (public - it also ships in
# signin.html). Empty means Google sign-in is off and fails closed.
GOOGLE_CLIENT_ID = os.environ.get("GOOGLE_CLIENT_ID", "")

MAGIC_LINK_TTL = 15 * 60          # 15 minutes, single-use
CODE_TTL = 10 * 60                # 10 minutes, single-use
MAX_CODE_ATTEMPTS = 5             # wrong guesses before a code is invalidated
SESSION_TTL = 30 * 24 * 3600      # 30 days — the IDLE window: a session
                                  # dies 30 days after its last use, and
                                  # each use slides the deadline forward
SESSION_ABSOLUTE_TTL = 180 * 24 * 3600  # 180 days from sign-in, hard cap
SESSION_SLIDE_MIN_GAIN = 3600     # rewrite expiry only when a slide gains
                                  # more than an hour (keeps reads read-only)
# Sign-in email rate limits (audit hardening, 2026-11-12). request-link
# sends real email through Resend's free tier (~3,000/month), so an
# uncapped endpoint lets a script burn the whole quota and lock every
# parent out of sign-in. Fixed windows, counted in the rate_limits
# table; the global daily cap bounds the worst case no matter how many
# addresses or IPs an attacker rotates through.
SIGNIN_EMAIL_PER_HOUR = 10         # per email address
SIGNIN_IP_PER_HOUR = 30           # per source IP (households share one)
SIGNIN_GLOBAL_PER_DAY = 200       # total sign-in emails per day
EMAIL_RE = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")

# App Store review demo account (2026-12-06). The reviewer signs in
# with DEMO_EMAIL + DEMO_CODE — a fixed 6-digit code, no inbox access
# needed. Scoped strictly to DEMO_EMAIL (see the verify-code bypass);
# it cannot sign in any other account. The demo parent + learner +
# Premium are seeded by _ensure_demo_account() in _db().
DEMO_EMAIL = "demo@gharlearn.com"
DEMO_CODE = "123456"
DEMO_CHILD_NAME = "Alex"
DEMO_FRIEND_EMAIL = "demo-friend@gharlearn.com"
DEMO_GROUP_CODE = "DEMO-4827"
DEMO_GROUP_NAME = "Ghar Demo Family"


_SCHEMA_READY = False
_LAST_HOUSEKEEPING = 0.0


def _housekeeping(conn: sqlite3.Connection) -> None:
    """Throttled table hygiene (audit L6, 2026-11-13): expired
    sessions, spent magic links and codes, stale rate-limit windows
    and the per-IP logs used to grow forever - the sign-in log's own
    5,000-row cap was the only exception. Runs at most once an hour
    per process, from _db; failures are swallowed so housekeeping can
    never break a request."""
    global _LAST_HOUSEKEEPING
    now = time.time()
    if now - _LAST_HOUSEKEEPING < 3600:
        return
    _LAST_HOUSEKEEPING = now
    try:
        conn.execute("DELETE FROM sessions WHERE expires_at < ?", (now,))
        conn.execute("DELETE FROM magic_links WHERE used = 1 OR expires_at < ?", (now,))
        conn.execute("DELETE FROM signin_codes WHERE used = 1 OR expires_at < ?",
                     (now - 86400,))
        # rate_limits windows come in two scales - hourly (ts//3600,
        # a big number) and daily (ts//86400) - clear each on its own
        # scale; the old cleanup compared both against the daily
        # scale, so hourly rows were never deleted at all.
        conn.execute("DELETE FROM rate_limits WHERE window > 100000 AND window < ?",
                     (int(now) // 3600 - 72,))
        conn.execute("DELETE FROM rate_limits WHERE window <= 100000 AND window < ?",
                     (int(now) // 86400 - 3,))
        for tbl in ("group_create_log", "score_post_log"):
            if conn.execute("SELECT name FROM sqlite_master WHERE type='table'"
                            " AND name = ?", (tbl,)).fetchone():
                conn.execute(f"DELETE FROM {tbl} WHERE created_at < ?",
                             (now - 2 * 86400,))
        conn.commit()
    except Exception:
        try:
            conn.rollback()
        except Exception:
            pass


def _ensure_demo_leaderboard(conn, parent_id: str, child_id: str, now: float) -> None:
    """Seed a demo leaderboard group with one Premium demo friend —
    but do NOT join the demo learner to it. The reviewer should see
    the real flow (nickname, parental gate, group join, safeguards);
    review notes give them DEMO_GROUP_CODE, and Maya is already inside
    so Friend Games has an actual opponent once they join. Demo-only
    rows. No-op until the leaderboard tables exist (fresh DBs create
    them in leaderboard._db after accounts._db)."""
    tables = {r["name"] for r in conn.execute(
        "SELECT name FROM sqlite_master WHERE type = 'table'").fetchall()}
    if not {"groups", "scores", "leaderboard_identity"} <= tables:
        return
    # Demo friend: a separate Premium parent + learner, because paid
    # duels require Premium on BOTH sides and a real child identity.
    frow = conn.execute("SELECT id FROM parents WHERE email = ?",
                        (DEMO_FRIEND_EMAIL,)).fetchone()
    friend_parent_id = frow["id"] if frow else secrets.token_hex(12)
    if not frow:
        conn.execute("INSERT INTO parents (id, email, created_at) VALUES (?, ?, ?)",
                     (friend_parent_id, DEMO_FRIEND_EMAIL, now))
    pcols = [r["name"] for r in conn.execute("PRAGMA table_info(parents)").fetchall()]
    sets = [c + " = 1" for c in ("unlocked", "unlocked_apple") if c in pcols]
    if sets:
        conn.execute(f"UPDATE parents SET {', '.join(sets)} WHERE id = ?",
                     (friend_parent_id,))
    fkid = conn.execute(
        "SELECT id FROM children WHERE parent_id = ? ORDER BY created_at LIMIT 1",
        (friend_parent_id,)).fetchone()
    friend_child_id = fkid["id"] if fkid else secrets.token_hex(12)
    if not fkid:
        conn.execute(
            "INSERT INTO children (id, parent_id, name, xp, quiz_free_used, created_at) "
            "VALUES (?, ?, 'Maya', 180, 0, ?)",
            (friend_child_id, friend_parent_id, now))
    gcols = [r["name"] for r in conn.execute("PRAGMA table_info(groups)").fetchall()]
    cols, vals = ["code", "created_at"], [DEMO_GROUP_CODE, now]
    for col, val in (("name", DEMO_GROUP_NAME), ("owner_parent_id", friend_parent_id),
                     ("owner_child_id", friend_child_id)):
        if col in gcols:
            cols.append(col); vals.append(val)
    conn.execute(
        f"INSERT OR IGNORE INTO groups ({', '.join(cols)}) "
        f"VALUES ({', '.join('?' * len(cols))})", vals)
    # One-time cleanup of the first seed (2026-12-10), which wrongly
    # auto-joined Alex and made him group owner. Keyed to that exact
    # state — demo learner as owner — so it can never remove a
    # reviewer who joins through the real flow (joining never makes
    # you owner). After this runs once, Maya owns the group.
    if "owner_child_id" in gcols:
        grow = conn.execute("SELECT owner_child_id FROM groups WHERE code = ?",
                            (DEMO_GROUP_CODE,)).fetchone()
        if grow and grow["owner_child_id"] == child_id:
            ident = conn.execute(
                "SELECT nickname FROM leaderboard_identity WHERE child_id = ? AND group_code = ?",
                (child_id, DEMO_GROUP_CODE)).fetchone()
            conn.execute("DELETE FROM leaderboard_identity WHERE child_id = ? AND group_code = ?",
                         (child_id, DEMO_GROUP_CODE))
            if ident:
                conn.execute("DELETE FROM scores WHERE group_code = ? AND nickname = ?",
                             (DEMO_GROUP_CODE, ident["nickname"]))
            owner_sets = ["owner_child_id = ?"]
            owner_vals = [friend_child_id]
            if "owner_parent_id" in gcols:
                owner_sets.append("owner_parent_id = ?")
                owner_vals.append(friend_parent_id)
            conn.execute(f"UPDATE groups SET {', '.join(owner_sets)} WHERE code = ?",
                         (*owner_vals, DEMO_GROUP_CODE))
    scols = [r["name"] for r in conn.execute("PRAGMA table_info(scores)").fetchall()]
    for kid_id, nick, owner, xp in ((friend_child_id, "Maya", friend_parent_id, 180),):
        conn.execute(
            """INSERT INTO leaderboard_identity
                 (child_id, group_code, nickname, group_name, updated_at)
               VALUES (?, ?, ?, ?, ?)
               ON CONFLICT(child_id) DO UPDATE SET
                 group_code = excluded.group_code, nickname = excluded.nickname,
                 group_name = excluded.group_name, updated_at = excluded.updated_at""",
            (kid_id, DEMO_GROUP_CODE, nick, DEMO_GROUP_NAME, now))
        cols = ["group_code", "nickname", "xp", "quiz_streak_best",
                "quiz_correct_total", "missions_done", "day_streak", "updated_at"]
        vals = [DEMO_GROUP_CODE, nick, xp, 4, 18, 3, 0, now]
        if "parent_id" in scols:
            cols.append("parent_id"); vals.append(owner)
        conn.execute(
            f"INSERT OR IGNORE INTO scores ({', '.join(cols)}) "
            f"VALUES ({', '.join('?' * len(cols))})", vals)


def _ensure_demo_account(conn: sqlite3.Connection) -> None:
    """Seed the App Store review demo account (2026-12-06). Idempotent:
    only creates the parent + learner when they are missing, and
    re-asserts Premium unlocked so the reviewer always lands on a
    Premium account even if the row was somehow altered. Demo data
    only — no real user, no real purchase. Called from _db() once per
    process (after the schema is ready)."""
    now = time.time()
    row = conn.execute("SELECT id FROM parents WHERE email = ?", (DEMO_EMAIL,)).fetchone()
    if row:
        parent_id = row["id"]
    else:
        parent_id = secrets.token_hex(12)
        conn.execute(
            "INSERT INTO parents (id, email, created_at) VALUES (?, ?, ?)",
            (parent_id, DEMO_EMAIL, now),
        )
    # Premium unlocked on BOTH rails so the effective unlock is True
    # whichever side the app reads. The *_at timestamps are set so the
    # dashboard shows a purchase date, not a blank.
    pcols = [r["name"] for r in conn.execute("PRAGMA table_info(parents)").fetchall()]
    sets = []
    params = []
    if "unlocked" in pcols:
        sets.append("unlocked = 1")
    if "unlocked_at" in pcols:
        sets.append("unlocked_at = ?")
        params.append(now)
    if "unlocked_apple" in pcols:
        sets.append("unlocked_apple = 1")
    if "apple_unlocked_at" in pcols:
        sets.append("apple_unlocked_at = ?")
        params.append(now)
    if sets:
        conn.execute(
            f"UPDATE parents SET {', '.join(sets)} WHERE id = ?",
            (*params, parent_id),
        )
    # One learner, so the app auto-selects them at sign-in.
    kid = conn.execute(
        "SELECT id FROM children WHERE parent_id = ? ORDER BY created_at LIMIT 1",
        (parent_id,),
    ).fetchone()
    if kid:
        child_id = kid["id"]
    else:
        child_id = secrets.token_hex(12)
        conn.execute(
            "INSERT INTO children (id, parent_id, name, xp, quiz_free_used, created_at) "
            "VALUES (?, ?, ?, 0, 0, ?)",
            (child_id, parent_id, DEMO_CHILD_NAME, now),
        )
    # Game notifications on, matching the app's default-on.
    conn.execute(
        "INSERT OR IGNORE INTO parent_prefs (parent_id, game_notify) VALUES (?, 1)",
        (parent_id,),
    )
    conn.execute(
        "UPDATE parent_prefs SET game_notify = 1 WHERE parent_id = ?",
        (parent_id,),
    )
    _ensure_demo_leaderboard(conn, parent_id, child_id, now)


def _db() -> sqlite3.Connection:
    DB_PATH.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(DB_PATH, timeout=10)
    conn.row_factory = sqlite3.Row
    # Audit M5 (2026-11-13): WAL lets readers and writers overlap
    # instead of serialising on one lock, and busy_timeout makes a
    # contended write wait briefly instead of failing the request
    # with "database is locked".
    conn.execute("PRAGMA journal_mode = WAL")
    conn.execute("PRAGMA busy_timeout = 10000")
    _housekeeping(conn)
    global _SCHEMA_READY
    if _SCHEMA_READY:
        return conn
    conn.execute(
        """CREATE TABLE IF NOT EXISTS parents (
               id TEXT PRIMARY KEY,
               email TEXT NOT NULL UNIQUE,
               created_at REAL NOT NULL)"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS magic_links (
               token_hash TEXT PRIMARY KEY,
               parent_id TEXT NOT NULL,
               email TEXT NOT NULL,
               expires_at REAL NOT NULL,
               used INTEGER NOT NULL DEFAULT 0,
               created_at REAL NOT NULL,
               FOREIGN KEY (parent_id) REFERENCES parents(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS sessions (
               token TEXT PRIMARY KEY,
               parent_id TEXT NOT NULL,
               expires_at REAL NOT NULL,
               created_at REAL NOT NULL,
               FOREIGN KEY (parent_id) REFERENCES parents(id))"""
    )
    # 6-digit sign-in codes (code-first sign-in, added 2026-11-10).
    # Only the SHA-256 hash is stored; attempts counts wrong guesses
    # so a 6-digit code (1M possibilities) cannot be brute-forced.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS signin_codes (
               code_hash TEXT PRIMARY KEY,
               parent_id TEXT NOT NULL,
               email TEXT NOT NULL,
               expires_at REAL NOT NULL,
               used INTEGER NOT NULL DEFAULT 0,
               attempts INTEGER NOT NULL DEFAULT 0,
               created_at REAL NOT NULL,
               FOREIGN KEY (parent_id) REFERENCES parents(id))"""
    )
    # Sign-in log (2026-11-13, Som's ask): one row per SUCCESSFUL
    # sign-in with the method used. Resend shows email sign-ins, but
    # Google sign-ins left no trace anywhere - this is that record.
    # Owner-readable via the database only; never exposed by the API.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS signin_log (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               parent_id TEXT NOT NULL,
               email TEXT NOT NULL,
               method TEXT NOT NULL,
               at REAL NOT NULL)"""
    )
    # Rate-limit counters (2026-11-12): one row per (key, window).
    conn.execute(
        """CREATE TABLE IF NOT EXISTS rate_limits (
               key TEXT NOT NULL,
               window INTEGER NOT NULL,
               count INTEGER NOT NULL DEFAULT 0,
               PRIMARY KEY (key, window))"""
    )
    # Ask Bhunte log (2026-11-12, app/ask.py): every question + answer,
    # so a parent can read their child's history; the daily cap counts
    # today's rows. Deleted with the child / the account.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS ask_log (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               child_id TEXT NOT NULL,
               parent_id TEXT NOT NULL,
               day TEXT NOT NULL,
               question TEXT NOT NULL,
               answer TEXT NOT NULL,
               created_at REAL NOT NULL)"""
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_ask_log_child_day ON ask_log (child_id, day)"
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS children (
               id TEXT PRIMARY KEY,
               parent_id TEXT NOT NULL,
               name TEXT NOT NULL,
               xp INTEGER NOT NULL DEFAULT 0,
               quiz_free_used INTEGER NOT NULL DEFAULT 0,
               created_at REAL NOT NULL,
               FOREIGN KEY (parent_id) REFERENCES parents(id))"""
    )
    # Migration: Stripe one-time unlock (added 2026-11-16, built
    # 2026-11-09). unlocked=1 means this family bought the $9.99 web
    # unlock (set only by the verified Stripe webhook in stripe_pay —
    # never by the client). stripe_* ids are kept for support lookups
    # and for matching a refund to the family it came from.
    pcols = [r["name"] for r in conn.execute("PRAGMA table_info(parents)").fetchall()]
    if "unlocked" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN unlocked INTEGER NOT NULL DEFAULT 0")
    if "unlocked_at" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN unlocked_at REAL")
    if "stripe_customer_id" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN stripe_customer_id TEXT")
    if "stripe_session_id" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN stripe_session_id TEXT")
    if "stripe_payment_intent" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN stripe_payment_intent TEXT")
    # Migration: Apple one-time unlock (added 2026-12-02, Ghar 1.1 Phase 2).
    # unlocked_apple=1 means this family bought the $9.99 in-app purchase
    # (StoreKit 2), set only by the verified /accounts/apple-claim or by
    # an App Store Server Notification (REFUND_REVERSED reinstates it).
    # The effective unlock is unlocked OR unlocked_apple; a refund on one
    # rail revokes ONLY that rail. apple_* ids are kept for support
    # lookups and for matching a notification to the family it came
    # from; app_account_token is the StoreKit appAccountToken UUID the
    # app attaches at purchase (Phase 4 binds it to the parent).
    if "unlocked_apple" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN unlocked_apple INTEGER NOT NULL DEFAULT 0")
    if "apple_original_transaction_id" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN apple_original_transaction_id TEXT")
    if "apple_transaction_id" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN apple_transaction_id TEXT")
    if "apple_unlocked_at" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN apple_unlocked_at REAL")
    if "apple_environment" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN apple_environment TEXT")
    if "app_account_token" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN app_account_token TEXT")
    if "apple_revoked_at" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN apple_revoked_at REAL")
    if "stripe_revoked_at" not in pcols:
        conn.execute("ALTER TABLE parents ADD COLUMN stripe_revoked_at REAL")
    # Migration: certificate award date (added with the per-account cert).
    cols = [r["name"] for r in conn.execute("PRAGMA table_info(children)").fetchall()]
    if "cert_earned_at" not in cols:
        conn.execute("ALTER TABLE children ADD COLUMN cert_earned_at REAL")
    # Migration: spendable XP balance (added 2026-11-11). children.xp is
    # the lifetime total earned (never decreases); xp_spent is the total
    # spent, so spendable = xp - xp_spent. spend_keys records each spend
    # by its client-generated idempotency key, so a retry or a double-tap
    # can never deduct twice.
    if "xp_spent" not in cols:
        conn.execute("ALTER TABLE children ADD COLUMN xp_spent INTEGER NOT NULL DEFAULT 0")
    conn.execute(
        """CREATE TABLE IF NOT EXISTS xp_daily (
               child_id TEXT NOT NULL,
               day TEXT NOT NULL,
               gained INTEGER NOT NULL DEFAULT 0,
               PRIMARY KEY (child_id, day),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS spend_keys (
               key TEXT PRIMARY KEY,
               child_id TEXT NOT NULL,
               amount INTEGER NOT NULL,
               reason TEXT NOT NULL DEFAULT '',
               spendable INTEGER NOT NULL,
               created_at REAL NOT NULL,
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS progress (
               child_id TEXT NOT NULL,
               deck_id TEXT NOT NULL,
               heard_json TEXT NOT NULL DEFAULT '[]',
               updated_at REAL NOT NULL,
               PRIMARY KEY (child_id, deck_id),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS missions (
               child_id TEXT NOT NULL,
               mission_id TEXT NOT NULL,
               status TEXT NOT NULL,
               updated_at REAL NOT NULL,
               PRIMARY KEY (child_id, mission_id),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS shop (
               child_id TEXT NOT NULL,
               item_id TEXT NOT NULL,
               purchased_at REAL NOT NULL,
               PRIMARY KEY (child_id, item_id),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS mystery (
               child_id TEXT NOT NULL,
               item_id TEXT NOT NULL,
               earned_at REAL NOT NULL,
               PRIMARY KEY (child_id, item_id),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # --- Cross-device sync tables (added 2026-11-09) -------------------
    # Everything below mirrors a localStorage key the web client used to
    # keep on-device only. Same pattern as missions/shop/mystery: one
    # row per child (or per child+item), GET to pull, POST to push, merge
    # by union/max on the client. No new server, no new bill — these are
    # a few kilobytes per child in the same SQLite file.
    # Streak + daily challenge: count + last day the streak was kept, the
    # date the daily challenge was done, and the daily quiz progress.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS streaks (
               child_id TEXT PRIMARY KEY,
               count INTEGER NOT NULL DEFAULT 0,
               last_day TEXT NOT NULL DEFAULT '',
               daily_done TEXT NOT NULL DEFAULT '',
               daily_quiz_date TEXT NOT NULL DEFAULT '',
               daily_quiz_count INTEGER NOT NULL DEFAULT 0,
               updated_at REAL NOT NULL,
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # Danfe map: which places the child has found, and whether the
    # Explorer badge + treasure were already granted (once-only).
    conn.execute(
        """CREATE TABLE IF NOT EXISTS map_found (
               child_id TEXT NOT NULL,
               place_id TEXT NOT NULL,
               found_at REAL NOT NULL,
               PRIMARY KEY (child_id, place_id),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS map_state (
               child_id TEXT PRIMARY KEY,
               explorer_awarded INTEGER NOT NULL DEFAULT 0,
               updated_at REAL NOT NULL,
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # Deck completion rewards: which decks already paid their +25 XP
    # (stops a second device re-paying it when the deck is re-opened).
    conn.execute(
        """CREATE TABLE IF NOT EXISTS deck_rewards (
               child_id TEXT NOT NULL,
               deck_id TEXT NOT NULL,
               awarded_at REAL NOT NULL,
               PRIMARY KEY (child_id, deck_id),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # Trace / Try-It writing: per-word status, and which sections already
    # paid their Mystery Box (boxes is the unopened writing-box count).
    # trace_xp is the +2 XP guard: a word that was traced AND Try-It-passed
    # ends up with status 'done' (done outranks traced), so the +2 guard
    # can't be recovered from the status alone — it gets its own table.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS writing (
               child_id TEXT NOT NULL,
               word_id TEXT NOT NULL,
               status TEXT NOT NULL,
               updated_at REAL NOT NULL,
               PRIMARY KEY (child_id, word_id),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS trace_xp (
               child_id TEXT NOT NULL,
               word_id TEXT NOT NULL,
               paid_at REAL NOT NULL,
               PRIMARY KEY (child_id, word_id),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS writing_boxes (
               child_id TEXT NOT NULL,
               section TEXT NOT NULL,
               granted_at REAL NOT NULL,
               PRIMARY KEY (child_id, section),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS writing_state (
               child_id TEXT PRIMARY KEY,
               boxes INTEGER NOT NULL DEFAULT 0,
               updated_at REAL NOT NULL,
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # Suga the parrot: words the child taught him, and the last day he
    # was fed. fed_count is the lifetime "Fed N times" display count.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS suga_taught (
               child_id TEXT NOT NULL,
               word_id TEXT NOT NULL,
               taught_at REAL NOT NULL,
               PRIMARY KEY (child_id, word_id),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS suga_state (
               child_id TEXT PRIMARY KEY,
               fed_date TEXT NOT NULL DEFAULT '',
               fed_count INTEGER NOT NULL DEFAULT 0,
               updated_at REAL NOT NULL,
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # Migration: Suga's name (rename, added 2026-11-11). Last writer wins.
    suga_cols = [r["name"] for r in conn.execute("PRAGMA table_info(suga_state)").fetchall()]
    if "name" not in suga_cols:
        conn.execute("ALTER TABLE suga_state ADD COLUMN name TEXT NOT NULL DEFAULT ''")
    # My Ghar personalisation: the dog's name, the house name, and the
    # room layout (JSON). The shop items + treasures already sync via
    # /shop and /mystery; this is the rest of the room.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS myghar (
               child_id TEXT PRIMARY KEY,
               dog_name TEXT NOT NULL DEFAULT '',
               house_name TEXT NOT NULL DEFAULT '',
               layout_json TEXT NOT NULL DEFAULT '{}',
               updated_at REAL NOT NULL,
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # Migration: bones (dog growth, monotonic) + free decoration count
    # (first 3 shop items free). Both max-merge, so a stale device can
    # never lower them. Added 2026-11-11.
    myghar_cols = [r["name"] for r in conn.execute("PRAGMA table_info(myghar)").fetchall()]
    if "bones" not in myghar_cols:
        conn.execute("ALTER TABLE myghar ADD COLUMN bones INTEGER NOT NULL DEFAULT 0")
    if "free_used" not in myghar_cols:
        conn.execute("ALTER TABLE myghar ADD COLUMN free_used INTEGER NOT NULL DEFAULT 0")
    # Migration: DecoSet bonuses awarded + dog level-up claims + stored
    # decorations (added 2026-11-11, website features #4/#5/#11). All
    # three ride on the existing /myghar POST/GET as JSON strings.
    if "set_bonuses_json" not in myghar_cols:
        conn.execute("ALTER TABLE myghar ADD COLUMN set_bonuses_json TEXT NOT NULL DEFAULT '[]'")
    if "level_claimed_json" not in myghar_cols:
        conn.execute("ALTER TABLE myghar ADD COLUMN level_claimed_json TEXT NOT NULL DEFAULT '0'")
    if "stored_json" not in myghar_cols:
        conn.execute("ALTER TABLE myghar ADD COLUMN stored_json TEXT NOT NULL DEFAULT '{}'")
    # Games: per-game, per-day paid count + XP (the daily caps), and the
    # best score per game — with an optional difficulty slot, because
    # Memory and Scramble keep a best per difficulty (easy/med/hard) and
    # Memory's is lower-is-better (fewest moves). A missing difficulty
    # means the game's single overall best (e.g. Balloon Pop). Fetch is
    # stored here too as game 'fetch' (5 throws a day). Sounds/music +
    # themes are pure preferences and stay on-device.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS game_daily (
               child_id TEXT NOT NULL,
               game TEXT NOT NULL,
               day TEXT NOT NULL,
               paid INTEGER NOT NULL DEFAULT 0,
               xp_today INTEGER NOT NULL DEFAULT 0,
               updated_at REAL NOT NULL,
               PRIMARY KEY (child_id, game, day),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS game_best (
               child_id TEXT NOT NULL,
               game TEXT NOT NULL,
               difficulty TEXT NOT NULL DEFAULT 'overall',
               best INTEGER NOT NULL DEFAULT 0,
               updated_at REAL NOT NULL,
               PRIMARY KEY (child_id, game, difficulty),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # Quiz stats: best streak + total correct answers (also shared to the
    # leaderboard). The free-question counter already lives in /progress.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS quiz_stats (
               child_id TEXT PRIMARY KEY,
               streak_best INTEGER NOT NULL DEFAULT 0,
               correct_total INTEGER NOT NULL DEFAULT 0,
               updated_at REAL NOT NULL,
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # Per-day quiz tallies (2026-11-17): the lifetime counters above
    # cannot say what happened TODAY, which the dashboard summary and
    # Bhunte's learning recap both need. The client reports its own
    # Eastern day's counts alongside the lifetime save; max-merged.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS quiz_daily (
               child_id TEXT NOT NULL,
               day TEXT NOT NULL,
               correct INTEGER NOT NULL DEFAULT 0,
               attempted INTEGER NOT NULL DEFAULT 0,
               updated_at REAL NOT NULL,
               PRIMARY KEY (child_id, day),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # Shaky words (missed quiz words, synced between website and iOS app):
    # stores misses >= 0 with per-word updated_at so clearing/mastering a
    # word on one device (misses = 0 tombstone) clears it on every device
    # instead of resurrecting on the next sync.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS quiz_missed (
               child_id TEXT NOT NULL,
               word_id TEXT NOT NULL,
               misses INTEGER NOT NULL DEFAULT 1,
               updated_at REAL NOT NULL,
               PRIMARY KEY (child_id, word_id),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # Leaderboard identity: which nickname + group code this child uses,
    # so a new device reconnects to the same score instead of starting
    # blank. The scores themselves already live in the leaderboard table.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS leaderboard_identity (
               child_id TEXT PRIMARY KEY,
               group_code TEXT NOT NULL DEFAULT '',
               nickname TEXT NOT NULL DEFAULT '',
               group_name TEXT NOT NULL DEFAULT '',
               updated_at REAL NOT NULL,
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # My Name (Trace): the child's name in English + Devanagari.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS myname (
               child_id TEXT PRIMARY KEY,
               english TEXT NOT NULL DEFAULT '',
               devanagari TEXT NOT NULL DEFAULT '',
               updated_at REAL NOT NULL,
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # Streak reminders (added 2026-12-04): a parent's APNs device
    # tokens, and a per-child-per-day guard so a child is reminded
    # at most once a day. Tokens are keyed to the PARENT (the account
    # holder), never to a child — the notification goes to the parent's
    # phone. A token belongs to exactly one parent at a time; registering
    # it under a new parent removes it from the old one.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS device_tokens (
               parent_id TEXT NOT NULL,
               token TEXT NOT NULL,
               sandbox INTEGER NOT NULL DEFAULT 0,
               updated_at REAL NOT NULL,
               PRIMARY KEY (parent_id, token),
               FOREIGN KEY (parent_id) REFERENCES parents(id))"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS reminder_log (
               child_id TEXT NOT NULL,
               day TEXT NOT NULL,
               sent_at REAL NOT NULL,
               PRIMARY KEY (child_id, day),
               FOREIGN KEY (child_id) REFERENCES children(id))"""
    )
    # Per-parent notification preferences, separate from the device
    # token itself. game_notify gates duel-game pushes (challenge /
    # your-turn / result); the streak reminder is gated client-side
    # by the token only existing while its toggle is on. A parent who
    # wants streaks but not game pings (or the reverse) gets exactly
    # what they asked for.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS parent_prefs (
               parent_id TEXT PRIMARY KEY,
               game_notify INTEGER NOT NULL DEFAULT 0,
               streak_notify INTEGER NOT NULL DEFAULT 1,
               FOREIGN KEY (parent_id) REFERENCES parents(id))"""
    )
    pref_cols = [r["name"] for r in conn.execute("PRAGMA table_info(parent_prefs)").fetchall()]
    if "streak_notify" not in pref_cols:
        conn.execute(
            "ALTER TABLE parent_prefs ADD COLUMN streak_notify INTEGER NOT NULL DEFAULT 1"
        )
    # App Store review demo account (2026-12-06): seed it once the
    # schema exists, so the reviewer can sign in with the fixed code.
    _ensure_demo_account(conn)
    conn.commit()
    _SCHEMA_READY = True
    return conn


def _hash_token(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def _new_signin_code() -> str:
    """A 6-digit sign-in code, cryptographically random, zero-padded."""
    return f"{secrets.randbelow(1_000_000):06d}"


def _send_magic_link_email(email: str, link: str, code: str | None = None) -> None:
    """Send the sign-in email via Resend. Raises on failure.
    When a 6-digit code is given, the code is shown prominently and the
    magic link stays in the email as a backup way in."""
    if code:
        subject = "Your Ghar sign-in code"
        body_html = (
            "<p>Hi! Your Ghar sign-in code is:</p>"
            "<p style=\"font-size:28px; font-weight:bold; letter-spacing:6px; "
            f"margin:12px 0;\">{code}</p>"
            "<p>Enter this code on the sign-in page — it works once and "
            "expires in 10 minutes.</p>"
            "<p>Or sign in with the link instead:</p>"
            f"<p><a href=\"{link}\">Sign in to Ghar</a></p>"
        )
    else:
        subject = "Your Ghar sign-in link"
        body_html = (
            "<p>Hi! Click the link below to sign in to Ghar. "
            "It works once and expires in 15 minutes.</p>"
            f"<p><a href=\"{link}\">Sign in to Ghar</a></p>"
        )
    payload = json.dumps({
        "from": RESEND_FROM,
        "to": [email],
        "subject": subject,
        "html": body_html + "<p>If you didn't ask for this, you can ignore it.</p>",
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
    except urllib.error.HTTPError as e:
        try:
            body = e.read().decode("utf-8", "replace")
        except Exception:
            body = ""
        # The vendor's raw error body stays server-side (audit L7):
        # it can carry provider internals a caller should never see.
        print(f"accounts: resend HTTP {e.code}: {body[:200]}")
        raise HTTPException(status_code=502, detail="Email send failed — please try again in a moment.")


def _rate_limit_hit(conn: sqlite3.Connection, key: str, window_seconds: int) -> int:
    """Record one hit for key in the current fixed window; return the
    window's new count."""
    window = int(time.time()) // window_seconds
    conn.execute(
        "INSERT INTO rate_limits (key, window, count) VALUES (?, ?, 1) "
        "ON CONFLICT(key, window) DO UPDATE SET count = count + 1",
        (key, window),
    )
    row = conn.execute(
        "SELECT count FROM rate_limits WHERE key = ? AND window = ?",
        (key, window),
    ).fetchone()
    return row["count"]


def _client_ip(request: Request) -> str:
    """The caller's IP as our infrastructure reports it. Fly's proxy
    sets Fly-Client-IP itself, so callers cannot spoof it. The FIRST
    X-Forwarded-For value is client-supplied (audit M2, 2026-11-13)
    and worthless as a rate-limit key; only the last hop is used as a
    fallback."""
    fly_ip = (request.headers.get("fly-client-ip") or "").strip()
    if fly_ip:
        return fly_ip
    forwarded = request.headers.get("x-forwarded-for", "")
    if forwarded:
        return forwarded.split(",")[-1].strip()
    return request.client.host if request.client else "unknown"


# Abuse cap for the NON-email auth doors (Google sign-in, code
# verification): per-IP only. Those endpoints send no email, so they
# must never consume - or be blocked by - the email budgets (audit
# M1: 200 junk email requests used to lock out every sign-in method,
# and 10 junk requests naming a victim's email locked that victim
# out of Google sign-in entirely).
AUTH_IP_PER_HOUR = 60


def _enforce_auth_abuse_limits(conn: sqlite3.Connection, request: Request) -> None:
    ip = _client_ip(request)
    if _rate_limit_hit(conn, f"authip:{ip}", 3600) > AUTH_IP_PER_HOUR:
        conn.commit()
        raise HTTPException(
            status_code=429,
            detail="Too many attempts — please wait a little while and try again.",
        )
    conn.commit()


def _enforce_signin_rate_limits(conn: sqlite3.Connection, request: Request, email: str) -> None:
    """Email-sending sign-in caps ONLY (request-link). 429 when any
    cap is exceeded. The current attempt is counted first, so each cap
    is a hard ceiling; a tripped cap keeps its count."""
    ip = _client_ip(request)
    for key, window_seconds, cap in (
        (f"email:{email}", 3600, SIGNIN_EMAIL_PER_HOUR),
        (f"ip:{ip}", 3600, SIGNIN_IP_PER_HOUR),
        ("global:signin", 86400, SIGNIN_GLOBAL_PER_DAY),
    ):
        if _rate_limit_hit(conn, key, window_seconds) > cap:
            conn.commit()
            raise HTTPException(
                status_code=429,
                detail="Too many sign-in emails — please wait a little while and try again.",
            )
    # Opportunistic cleanup so the table stays tiny.
    conn.execute(
        "DELETE FROM rate_limits WHERE window < ?",
        (int(time.time()) // 86400 - 2,),
    )
    conn.commit()


def _slide_session(conn: sqlite3.Connection, token_hash: str, created_at: float, expires_at: float) -> None:
    """Sliding expiry (2026-11-12): using a session pushes its deadline
    to SESSION_TTL from now, but never past created_at +
    SESSION_ABSOLUTE_TTL. The row is rewritten only when the slide gains
    more than SESSION_SLIDE_MIN_GAIN."""
    new_expires = min(time.time() + SESSION_TTL, created_at + SESSION_ABSOLUTE_TTL)
    if new_expires > expires_at + SESSION_SLIDE_MIN_GAIN:
        conn.execute(
            "UPDATE sessions SET expires_at = ? WHERE token = ?",
            (new_expires, token_hash),
        )
        conn.commit()


def _effective_unlocked(parent):
    """(effective, stripe, apple) unlock state for a parent row.
    Effective = Stripe rail OR Apple rail (Ghar 1.1 Phase 2). Defensive
    about missing columns — a row read before the Apple migration ran
    has no unlocked_apple key yet."""
    try:
        stripe = bool(parent["unlocked"]) if "unlocked" in parent.keys() else False
    except Exception:
        stripe = False
    try:
        apple = bool(parent["unlocked_apple"]) if "unlocked_apple" in parent.keys() else False
    except Exception:
        apple = False
    return (stripe or apple, stripe, apple)


def _parent_from_session(conn: sqlite3.Connection, request: Request) -> sqlite3.Row:
    """Resolve the Bearer session token to a parent row. 401/expired otherwise."""
    auth = request.headers.get("authorization", "")
    if not auth.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="Missing session token")
    token = auth[7:].strip()
    token_hash = _hash_token(token)
    row = conn.execute(
        "SELECT p.*, s.created_at AS sess_created_at, s.expires_at AS sess_expires_at "
        "FROM sessions s JOIN parents p ON p.id = s.parent_id "
        "WHERE s.token = ? AND s.expires_at > ?",
        (token_hash, time.time()),
    ).fetchone()
    if not row:
        raise HTTPException(status_code=401, detail="Session expired or invalid")
    _slide_session(conn, token_hash, row["sess_created_at"], row["sess_expires_at"])
    return row


def _child_of_parent(conn: sqlite3.Connection, parent_id: str, child_id: str) -> sqlite3.Row:
    row = conn.execute(
        "SELECT * FROM children WHERE id = ? AND parent_id = ?",
        (child_id, parent_id),
    ).fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="Child not found")
    return row


_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")


def _is_date(s: str) -> bool:
    """Strict YYYY-MM-DD, with real month/day ranges."""
    if not isinstance(s, str) or not _DATE_RE.match(s):
        return False
    try:
        y, m, d = (int(x) for x in s.split("-"))
        return 1 <= m <= 12 and 1 <= d <= 31 and 2000 <= y <= 2100
    except ValueError:
        return False


class RequestLinkIn(BaseModel):
    email: str = Field(..., max_length=254)


class VerifyIn(BaseModel):
    token: str = Field(..., min_length=20, max_length=128)


class ChildIn(BaseModel):
    name: str = Field(..., min_length=1, max_length=60)


class ProgressIn(BaseModel):
    # deck_id is optional: when omitted, only the child's XP and quiz
    # counter are updated (quiz / sentences / builder award XP but don't
    # belong to a single deck).
    deck_id: str = Field("", max_length=60)
    heard: list = Field(default_factory=list)
    xp: int = Field(0, ge=0)
    quiz_free_used: int = Field(0, ge=0)


@router.post("/request-link")
def request_link(body: RequestLinkIn, request: Request):
    """Ask for a sign-in code + link. Always returns ok (never reveals
    whether the email is registered). Creates the parent row on first
    request. The email carries a 6-digit code (10 minutes, single-use)
    and the magic link as a backup."""
    email = body.email.strip().lower()
    if not EMAIL_RE.match(email):
        raise HTTPException(status_code=422, detail="Enter a valid email address")
    conn = _db()
    try:
        # App Store Review demo account: never send a real email via Resend or
        # trip the 10/hr email rate limit — the reviewer always uses DEMO_CODE.
        # Also re-ensure the demo row exists in case a prior test deleted it.
        if email == DEMO_EMAIL:
            _ensure_demo_account(conn)
            conn.commit()
            return {"ok": True}
        _enforce_signin_rate_limits(conn, request, email)
        row = conn.execute("SELECT id FROM parents WHERE email = ?", (email,)).fetchone()
        if row:
            parent_id = row["id"]
        else:
            parent_id = secrets.token_hex(12)
            conn.execute(
                "INSERT INTO parents (id, email, created_at) VALUES (?, ?, ?)",
                (parent_id, email, time.time()),
            )
        token = secrets.token_urlsafe(32)
        link = f"{WEB_ORIGIN}/signin.html?token={token}"
        conn.execute(
            "INSERT INTO magic_links (token_hash, parent_id, email, expires_at, used, created_at) "
            "VALUES (?, ?, ?, ?, 0, ?)",
            (_hash_token(token), parent_id, email, time.time() + MAGIC_LINK_TTL, time.time()),
        )
        # A 6-digit code for code-first sign-in (the link stays in the
        # email as a backup). A fresh request replaces any earlier code
        # for this email, so only the latest code works. The old rows
        # are deleted rather than marked used, and the insert retries
        # with a fresh code on a hash collision: the table's primary
        # key is the code hash, so a repeated random code — this email
        # re-rolling a past one, or two parents holding the same digits
        # at once (1-in-a-million per pair) — used to fail the insert
        # with a 500. Found during the 2026-11-12 security tests.
        code = _new_signin_code()
        conn.execute(
            "DELETE FROM signin_codes WHERE email = ?",
            (email,),
        )
        for _attempt in range(10):
            try:
                conn.execute(
                    "INSERT INTO signin_codes (code_hash, parent_id, email, expires_at, used, attempts, created_at) "
                    "VALUES (?, ?, ?, ?, 0, 0, ?)",
                    (_hash_token(code), parent_id, email, time.time() + CODE_TTL, time.time()),
                )
                break
            except sqlite3.IntegrityError:
                code = _new_signin_code()
        else:
            raise HTTPException(status_code=500, detail="Could not create a sign-in code")
        conn.commit()
        if not RESEND_API_KEY:
            # Fail closed (audit M7, fixed 2026-11-12): with no email key
            # there is no safe way to deliver the link, and returning it
            # in the response would let anyone sign in as any email.
            raise HTTPException(status_code=502, detail="Email is not configured on the server")
        _send_magic_link_email(email, link, code)
        return {"ok": True}
    finally:
        conn.close()


def _log_signin(conn: sqlite3.Connection, parent_id: str, method: str) -> None:
    """Record one successful sign-in. Best-effort by design: an audit
    line must never be the reason a real sign-in fails, so errors are
    swallowed. Trimmed to the newest 5,000 rows."""
    try:
        row = conn.execute(
            "SELECT email FROM parents WHERE id = ?", (parent_id,)
        ).fetchone()
        if not row:
            return
        conn.execute(
            "INSERT INTO signin_log (parent_id, email, method, at) VALUES (?, ?, ?, ?)",
            (parent_id, row["email"], method, time.time()),
        )
        conn.execute(
            "DELETE FROM signin_log WHERE id <= "
            "(SELECT id FROM signin_log ORDER BY id DESC LIMIT 1 OFFSET 5000)"
        )
        conn.commit()
    except Exception:
        pass


def _session_for_parent(conn: sqlite3.Connection, parent_id: str) -> dict:
    """Create a 30-day session for a parent and return the sign-in
    payload (same shape as POST /accounts/verify)."""
    session_token = secrets.token_urlsafe(32)
    conn.execute(
        "INSERT INTO sessions (token, parent_id, expires_at, created_at) VALUES (?, ?, ?, ?)",
        (_hash_token(session_token), parent_id, time.time() + SESSION_TTL, time.time()),
    )
    conn.commit()
    parent = conn.execute("SELECT * FROM parents WHERE id = ?", (parent_id,)).fetchone()
    kids = conn.execute(
        "SELECT id, name, xp, quiz_free_used FROM children WHERE parent_id = ? ORDER BY created_at",
        (parent_id,),
    ).fetchall()
    return {
        "session_token": session_token,
        "email": parent["email"],
        "unlocked": bool(parent["unlocked"] or parent["unlocked_apple"]),
        "children": [
            {"id": k["id"], "name": k["name"], "xp": k["xp"], "quiz_free_used": k["quiz_free_used"]}
            for k in kids
        ],
    }


@router.post("/verify")
def verify(body: VerifyIn):
    """Exchange a magic link token for a session. Single-use, 15 minutes."""
    conn = _db()
    try:
        row = conn.execute(
            "SELECT * FROM magic_links WHERE token_hash = ? AND used = 0 AND expires_at > ?",
            (_hash_token(body.token), time.time()),
        ).fetchone()
        if not row:
            raise HTTPException(status_code=401, detail="Link expired or already used")
        conn.execute("UPDATE magic_links SET used = 1 WHERE token_hash = ?", (row["token_hash"],))
        session_token = secrets.token_urlsafe(32)
        conn.execute(
            "INSERT INTO sessions (token, parent_id, expires_at, created_at) VALUES (?, ?, ?, ?)",
            (_hash_token(session_token), row["parent_id"], time.time() + SESSION_TTL, time.time()),
        )
        conn.commit()
        parent = conn.execute("SELECT * FROM parents WHERE id = ?", (row["parent_id"],)).fetchone()
        kids = conn.execute(
            "SELECT id, name, xp, quiz_free_used FROM children WHERE parent_id = ? ORDER BY created_at",
            (row["parent_id"],),
        ).fetchall()
        payload = {
            "session_token": session_token,
            "email": parent["email"],
            "children": [
                {"id": k["id"], "name": k["name"], "xp": k["xp"], "quiz_free_used": k["quiz_free_used"]}
                for k in kids
            ],
        }
        _log_signin(conn, row["parent_id"], "magic")
        return payload
    finally:
        conn.close()


class VerifyCodeIn(BaseModel):
    email: str = Field(..., max_length=254)
    code: str = Field(..., min_length=1, max_length=12)


@router.post("/verify-code")
def verify_code(body: VerifyCodeIn, request: Request):
    """Exchange a 6-digit sign-in code for a session. Single-use,
    10 minutes, max 5 wrong guesses per code. Returns the same
    payload as POST /accounts/verify."""
    email = body.email.strip().lower()
    code = body.code.strip()
    if not EMAIL_RE.match(email) or not code:
        raise HTTPException(status_code=401, detail="Code expired or incorrect")
    conn = _db()
    try:
        _enforce_auth_abuse_limits(conn, request)
        # App Store review demo account (2026-12-06): the fixed code
        # for DEMO_EMAIL only — no emailed code, no signin_codes row,
        # no expiry, no attempt counting. Scoped strictly to the demo
        # email; any other email falls through to the normal check.
        # secrets.compare_digest so the code comparison is constant-time.
        if email == DEMO_EMAIL and secrets.compare_digest(code, DEMO_CODE):
            demo = conn.execute(
                "SELECT id FROM parents WHERE email = ?", (email,)
            ).fetchone()
            if not demo:
                # Re-seed if a reviewer tested Delete Account on the demo account.
                _ensure_demo_account(conn)
                conn.commit()
                demo = conn.execute(
                    "SELECT id FROM parents WHERE email = ?", (email,)
                ).fetchone()
            if demo:
                payload = _session_for_parent(conn, demo["id"])
                _log_signin(conn, demo["id"], "demo")
                return payload
            raise HTTPException(status_code=401, detail="Code expired or incorrect")
        # The latest unused code for this email is the only live one
        # (a fresh request invalidates earlier codes).
        row = conn.execute(
            "SELECT * FROM signin_codes WHERE email = ? AND used = 0 AND expires_at > ? "
            "ORDER BY created_at DESC LIMIT 1",
            (email, time.time()),
        ).fetchone()
        if not row:
            raise HTTPException(status_code=401, detail="Code expired or incorrect")
        # Belt and braces (audit L1): account deletion removes the
        # codes too, but a code that somehow outlives its parent must
        # fail closed here, not crash on the missing row below.
        if not conn.execute("SELECT 1 FROM parents WHERE id = ?",
                            (row["parent_id"],)).fetchone():
            raise HTTPException(status_code=401, detail="Code expired or incorrect")
        if row["attempts"] >= MAX_CODE_ATTEMPTS:
            conn.execute("UPDATE signin_codes SET used = 1 WHERE code_hash = ?", (row["code_hash"],))
            conn.commit()
            raise HTTPException(status_code=401, detail="Code expired or incorrect")
        if _hash_token(code) != row["code_hash"]:
            # Atomic increment (audit M3): the old read-modify-write
            # lost counts when guesses landed at the same moment,
            # quietly multiplying how many guesses a code survived.
            conn.execute(
                "UPDATE signin_codes SET attempts = attempts + 1 WHERE code_hash = ?",
                (row["code_hash"],),
            )
            fresh = conn.execute(
                "SELECT attempts FROM signin_codes WHERE code_hash = ?",
                (row["code_hash"],),
            ).fetchone()
            if fresh and fresh["attempts"] >= MAX_CODE_ATTEMPTS:
                conn.execute(
                    "UPDATE signin_codes SET used = 1 WHERE code_hash = ?",
                    (row["code_hash"],),
                )
            conn.commit()
            raise HTTPException(status_code=401, detail="Code expired or incorrect")
        conn.execute("UPDATE signin_codes SET used = 1 WHERE code_hash = ?", (row["code_hash"],))
        payload = _session_for_parent(conn, row["parent_id"])
        _log_signin(conn, row["parent_id"], "code")
        return payload
    finally:
        conn.close()


class GoogleIn(BaseModel):
    id_token: str = Field(..., min_length=1, max_length=4096)


def _verify_google_id_token(id_token: str):
    """Verify a Google ID token with Google's tokeninfo endpoint and
    return the verified email, or None. Checks the token was issued
    for THIS app (aud == our client id), by Google, for a verified
    email. Any network or payload problem means None - fail closed."""
    if not GOOGLE_CLIENT_ID:
        return None
    try:
        url = ("https://oauth2.googleapis.com/tokeninfo?id_token="
               + urllib.parse.quote(id_token, safe=""))
        req = urllib.request.Request(url, headers={"User-Agent": "Ghar/1.0"})
        with urllib.request.urlopen(req, timeout=15) as resp:
            info = json.loads(resp.read().decode("utf-8"))
    except Exception:
        return None
    if info.get("aud") != GOOGLE_CLIENT_ID:
        return None
    if info.get("iss") not in ("accounts.google.com", "https://accounts.google.com"):
        return None
    if str(info.get("email_verified")).lower() != "true":
        return None
    email = str(info.get("email") or "").strip().lower()
    if not EMAIL_RE.match(email):
        return None
    return email


@router.post("/google")
def google_signin(body: GoogleIn, request: Request):
    """Sign in with Google: exchange a Google ID token (from the
    Sign in with Google button) for a Ghar session - the same payload
    as POST /accounts/verify. The account is the parent account for
    the Google email, so a parent who used email codes with the same
    address lands on the same account and the same children."""
    if not GOOGLE_CLIENT_ID:
        raise HTTPException(status_code=503, detail="Google sign-in is not configured on the server")
    email = _verify_google_id_token(body.id_token)
    if not email:
        raise HTTPException(status_code=401, detail="Google sign-in failed - try again")
    conn = _db()
    try:
        _enforce_auth_abuse_limits(conn, request)
        row = conn.execute("SELECT id FROM parents WHERE email = ?", (email,)).fetchone()
        if row:
            parent_id = row["id"]
        else:
            parent_id = secrets.token_hex(12)
            conn.execute(
                "INSERT INTO parents (id, email, created_at) VALUES (?, ?, ?)",
                (parent_id, email, time.time()),
            )
            conn.commit()
        payload = _session_for_parent(conn, parent_id)
        _log_signin(conn, parent_id, "google")
        return payload
    finally:
        conn.close()


@router.post("/sign-out")
def sign_out(request: Request):
    """Delete the presented session server-side (2026-11-12), so signing
    out really signs out — before this, the browser wiped its copy but a
    copied token kept working until expiry. Always returns ok: signing
    out an already-gone session is not an error, and the response must
    not reveal whether the token ever existed."""
    auth = request.headers.get("authorization", "")
    if auth.lower().startswith("bearer "):
        token = auth[7:].strip()
        conn = _db()
        try:
            # Streak reminders (2026-12-04): a sign-out also unregisters
            # the parent's devices, so a signed-out phone stops getting
            # reminders. Look the parent up from the session first.
            row = conn.execute(
                "SELECT parent_id FROM sessions WHERE token = ?",
                (_hash_token(token),),
            ).fetchone()
            if row:
                conn.execute(
                    "DELETE FROM device_tokens WHERE parent_id = ?",
                    (row["parent_id"],),
                )
            conn.execute("DELETE FROM sessions WHERE token = ?", (_hash_token(token),))
            conn.commit()
        finally:
            conn.close()
    return {"ok": True}


@router.get("/me")
def me(request: Request):
    """Who am I, and which children do I have? (Bearer session.)"""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        kids = conn.execute(
            "SELECT id, name, xp, quiz_free_used FROM children WHERE parent_id = ? ORDER BY created_at",
            (parent["id"],),
        ).fetchall()
        effective, stripe, apple = _effective_unlocked(parent)
        return {
            "email": parent["email"],
            "unlocked": effective,
            "unlocked_stripe": stripe,
            "unlocked_apple": apple,
            "unlocked_at": parent["unlocked_at"] if "unlocked_at" in parent.keys() else None,
            "apple_unlocked_at": parent["apple_unlocked_at"] if "apple_unlocked_at" in parent.keys() else None,
            "digest_opt_in": bool(parent["digest_opt_in"]) if "digest_opt_in" in parent.keys() else False,
            "children": [
                {"id": k["id"], "name": k["name"], "xp": k["xp"], "quiz_free_used": k["quiz_free_used"]}
                for k in kids
            ],
        }
    finally:
        conn.close()



@router.get("/me/overview")
def me_overview(request: Request):
    """Everything the parent dashboard renders, in ONE response
    (2026-11-13): the dashboard used to fan out to 14 per-child
    endpoints for every child - 30+ requests and one long wake for a
    four-child family. Each section below is produced by the very
    handler that serves the individual endpoint, so the shapes can
    never drift apart. A section that fails comes back as {} - the
    same tolerance the dashboard's own per-call catches always had.
    The individual endpoints are unchanged for every other caller."""
    base = me(request)
    sections = (
        ("progress", get_progress),
        ("missions", get_missions),
        ("shop", get_shop),
        ("mystery", get_mystery),
        ("streak", get_streak),
        ("quiz_stats", get_quiz_stats),
        ("shaky_words", get_shaky_words),
        ("today", get_today),
        ("map", get_map),
        ("deck_rewards", get_deck_rewards),
        ("writing", get_writing),
        ("suga", get_suga),
        ("myghar", get_myghar),
        ("games", get_games),
        ("identity", get_leaderboard_identity),
        ("myname", get_myname),
    )
    children = []
    for kid in base["children"]:
        entry = dict(kid)
        for key, fn in sections:
            try:
                entry[key] = fn(kid["id"], request)
            except Exception:
                entry[key] = {}
        children.append(entry)
    return {"email": base["email"], "unlocked": base.get("unlocked", False),
            "unlocked_stripe": base.get("unlocked_stripe", False),
            "unlocked_apple": base.get("unlocked_apple", False),
            "apple_unlocked_at": base.get("apple_unlocked_at"),
            "digest_opt_in": base.get("digest_opt_in", False), "children": children}


@router.post("/checkout")
def create_checkout_session(request: Request):
    """Create a Stripe Checkout Session for the $9.99 one-time family
    unlock. Requires the parent session token. One purchase unlocks the
    whole family account (all children). Returns {"checkout_url": ...}
    — the browser redirects there to pay, then returns to the site.
    If the family is already unlocked, returns 409 (no duplicate
    charge). If STRIPE_SECRET_KEY is not configured, returns 503.
    Auth runs first: a missing session is 401 even when payments are
    not configured yet."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        secret_key = _stripe_secret_key()
        if not secret_key:
            raise HTTPException(status_code=503, detail="Payments are not configured yet")
        if _effective_unlocked(parent)[0]:
            raise HTTPException(status_code=409, detail="This family is already unlocked")
        stripe.api_key = secret_key
        try:
            session = stripe.checkout.Session.create(
                mode="payment",
                line_items=[{
                    "price_data": {
                        "currency": "usd",
                        "unit_amount": STRIPE_PRICE_CENTS,
                        "product_data": {"name": STRIPE_PRODUCT_NAME},
                    },
                    "quantity": 1,
                }],
                metadata={"parent_id": parent["id"]},
                success_url=WEB_ORIGIN + "/?unlocked=1",
                cancel_url=WEB_ORIGIN + "/?unlocked=0",
            )
        except Exception as e:
            raise HTTPException(status_code=502, detail=f"Could not start checkout ({e})")
        return {"checkout_url": session.url}
    finally:
        conn.close()


@router.post("/children")
def create_child(body: ChildIn, request: Request):
    """Add a learner profile (name only). One unlock covers the whole family."""
    name = body.name.strip()
    if not name:
        raise HTTPException(status_code=422, detail="Name can't be blank")
    if is_blocked(name):
        raise HTTPException(status_code=422, detail="That name isn't allowed — please pick another.")
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        # Cap (Som, 2026-11-12): at most 20 learner profiles per account.
        n_children = conn.execute(
            "SELECT COUNT(*) AS n FROM children WHERE parent_id = ?", (parent["id"],)
        ).fetchone()["n"]
        if n_children >= 20:
            raise HTTPException(status_code=422, detail="Learner profile limit reached — up to 20 per account.")
        child_id = secrets.token_hex(12)
        conn.execute(
            "INSERT INTO children (id, parent_id, name, xp, quiz_free_used, created_at) "
            "VALUES (?, ?, ?, 0, 0, ?)",
            (child_id, parent["id"], name, time.time()),
        )
        conn.commit()
        return {"id": child_id, "name": name, "xp": 0, "quiz_free_used": 0}
    finally:
        conn.close()


@router.get("/children/{child_id}/progress")
def get_progress(child_id: str, request: Request):
    """A child's full progress: XP, quiz free count, and heard words per deck."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        child = _child_of_parent(conn, parent["id"], child_id)
        rows = conn.execute(
            "SELECT deck_id, heard_json FROM progress WHERE child_id = ?", (child_id,)
        ).fetchall()
        # xp is the lifetime total earned; xp_spent is the total spent, so
        # spendable is the wallet balance (never negative).
        xp_spent = child["xp_spent"] or 0
        return {
            "child_id": child["id"],
            "name": child["name"],
            "xp": child["xp"],
            "xp_spent": xp_spent,
            "spendable": max(child["xp"] - xp_spent, 0),
            "quiz_free_used": child["quiz_free_used"],
            "cert_earned_at": child["cert_earned_at"],
            "heard": {r["deck_id"]: json.loads(r["heard_json"]) for r in rows},
        }
    finally:
        conn.close()


# Daily XP gain ceiling (Som, 2026-11-12): the per-call ceiling below
# stops one forged push, but the same account could call repeatedly and
# stack gains without limit. A child's server-side XP can now grow by
# at most DAILY_XP_CAP per Eastern day; pushes past the cap are CLAMPED
# to the cap rather than rejected, so honest play never errors — the
# total simply stops rising until tomorrow. Friend-game rewards flow
# through this same endpoint (the client applies them as totals), so
# they count toward the day like everything else.
DAILY_XP_CAP = 2000

try:
    from zoneinfo import ZoneInfo as _ZoneInfo

    _EASTERN = _ZoneInfo("America/New_York")
except Exception:  # minimal image without tzdata — fall back to UTC
    from datetime import timezone as _tz

    _EASTERN = _tz.utc


def _today_eastern() -> str:
    from datetime import datetime

    return datetime.now(_EASTERN).strftime("%Y-%m-%d")


@router.post("/children/{child_id}/progress")
def save_progress(child_id: str, body: ProgressIn, request: Request):
    """Save progress. With a deck_id, upserts that deck's heard list;
    always updates the child's XP and quiz free count. Called by the web
    pages whenever progress changes.

    Validation (added 2026-11-09, security fix): the client sends XP and
    the quiz free counter as totals, so without checks a forged request
    could set an arbitrary total. XP and quiz_free_used are monotonic
    (they never decrease — the web client max-merges on pull, so it
    always pushes >= the server value), and a single call may add at
    most 1000 XP (the largest real award is +25; 1000 allows a full
    offline batch / first sign-in carry-over) and at most 5 free
    questions (there are only 5 free questions total). Heard lists are
    capped at 200 entries. A rejected push does not lose progress: the
    web client keeps its local copy and swallows the error."""
    heard = [str(w)[:60] for w in body.heard if isinstance(w, str)][:200]
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        child = _child_of_parent(conn, parent["id"], child_id)
        if body.xp < child["xp"]:
            raise HTTPException(status_code=422, detail="XP cannot decrease")
        if body.xp < (child["xp_spent"] or 0):
            raise HTTPException(status_code=422, detail="XP cannot go below what was spent")
        if body.xp - child["xp"] > 1000:
            raise HTTPException(status_code=422, detail="XP gain too large for one update")
        gain = body.xp - child["xp"]
        accepted_xp = body.xp
        if gain > 0:
            day = _today_eastern()
            drow = conn.execute(
                "SELECT gained FROM xp_daily WHERE child_id = ? AND day = ?",
                (child_id, day),
            ).fetchone()
            gained_today = drow["gained"] if drow else 0
            applied = min(gain, max(0, DAILY_XP_CAP - gained_today))
            accepted_xp = child["xp"] + applied
            conn.execute(
                """INSERT INTO xp_daily (child_id, day, gained) VALUES (?, ?, ?)
                   ON CONFLICT(child_id, day) DO UPDATE SET gained = excluded.gained""",
                (child_id, day, gained_today + applied),
            )
        if body.quiz_free_used < child["quiz_free_used"]:
            raise HTTPException(status_code=422, detail="Quiz free count cannot decrease")
        if body.quiz_free_used - child["quiz_free_used"] > 5:
            raise HTTPException(status_code=422, detail="Quiz free count gain too large for one update")
        if body.deck_id:
            conn.execute(
                """INSERT INTO progress (child_id, deck_id, heard_json, updated_at)
                   VALUES (?, ?, ?, ?)
                   ON CONFLICT(child_id, deck_id) DO UPDATE SET
                     heard_json = excluded.heard_json,
                     updated_at = excluded.updated_at""",
                (child_id, body.deck_id, json.dumps(heard), time.time()),
            )
        conn.execute(
            "UPDATE children SET xp = ?, quiz_free_used = ? WHERE id = ?",
            (accepted_xp, body.quiz_free_used, child_id),
        )
        conn.commit()
        return {"ok": True, "xp": accepted_xp}
    finally:
        conn.close()


class SpendIn(BaseModel):
    # A spend of XP from the child's wallet (shop, Suga feed/teach/mimic,
    # rename, Bagh-Chal hints). amount must be positive and no larger
    # than the spendable balance (xp - xp_spent). key is a client-generated
    # idempotency key: re-posting the same key returns the stored result
    # without deducting again, so a retry or a double-tap can never
    # double-charge.
    amount: int = Field(..., ge=1, le=100000)
    reason: str = Field("", max_length=60)
    key: str = Field(..., min_length=8, max_length=128)


@router.post("/children/{child_id}/spend")
def spend_xp(child_id: str, body: SpendIn, request: Request):
    """Deduct XP from the spendable balance. The deduction is atomic
    (one UPDATE with the balance check in the WHERE clause) and
    idempotent on the client key. Returns the new balance."""
    reason = (body.reason or "").strip()[:60]
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        # Idempotency: a key already seen for this child returns the
        # stored result — the spend is NOT applied a second time.
        prior = conn.execute(
            "SELECT amount, spendable FROM spend_keys WHERE key = ? AND child_id = ?",
            (body.key, child_id),
        ).fetchone()
        if prior:
            child = conn.execute(
                "SELECT xp, xp_spent FROM children WHERE id = ?", (child_id,)
            ).fetchone()
            return {"ok": True, "deducted": 0, "amount": prior["amount"],
                    "xp_earned": child["xp"], "xp_spent": child["xp_spent"],
                    "spendable": prior["spendable"]}
        # Atomic deduct: the balance check lives in the WHERE clause, so
        # two concurrent spends cannot both pass on the same balance.
        cur = conn.execute(
            "UPDATE children SET xp_spent = xp_spent + ? "
            "WHERE id = ? AND xp - xp_spent >= ?",
            (body.amount, child_id, body.amount),
        )
        if cur.rowcount == 0:
            raise HTTPException(status_code=422, detail="Not enough XP")
        child = conn.execute(
            "SELECT xp, xp_spent FROM children WHERE id = ?", (child_id,)
        ).fetchone()
        spendable = max(child["xp"] - child["xp_spent"], 0)
        conn.execute(
            "INSERT INTO spend_keys (key, child_id, amount, reason, spendable, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            (body.key, child_id, body.amount, reason, spendable, time.time()),
        )
        conn.commit()
        return {"ok": True, "deducted": body.amount, "amount": body.amount,
                "xp_earned": child["xp"], "xp_spent": child["xp_spent"],
                "spendable": spendable}
    finally:
        conn.close()


@router.get("/children/{child_id}/missions")
def get_missions(child_id: str, request: Request):
    """A child's mission state: {mission_id: 'done' | 'verified'}."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        rows = conn.execute(
            "SELECT mission_id, status FROM missions WHERE child_id = ?", (child_id,)
        ).fetchall()
        return {r["mission_id"]: r["status"] for r in rows}
    finally:
        conn.close()


class MissionIn(BaseModel):
    mission_id: str = Field(..., min_length=1, max_length=60)
    status: str = Field(..., pattern="^(done|verified)$")


@router.post("/children/{child_id}/missions")
def save_mission(child_id: str, body: MissionIn, request: Request):
    """Mark a mission done or verified for a child. 'verified' outranks 'done'."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        existing = conn.execute(
            "SELECT status FROM missions WHERE child_id = ? AND mission_id = ?",
            (child_id, body.mission_id),
        ).fetchone()
        if existing and existing["status"] == "verified" and body.status == "done":
            return {"ok": True}
        conn.execute(
            """INSERT INTO missions (child_id, mission_id, status, updated_at)
               VALUES (?, ?, ?, ?)
               ON CONFLICT(child_id, mission_id) DO UPDATE SET
                 status = excluded.status,
                 updated_at = excluded.updated_at""",
            (child_id, body.mission_id, body.status, time.time()),
        )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


class ShopIn(BaseModel):
    item_id: str = Field(..., min_length=1, max_length=60)


@router.get("/children/{child_id}/shop")
def get_shop(child_id: str, request: Request):
    """The shop items a child owns (bought with XP)."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        rows = conn.execute(
            "SELECT item_id FROM shop WHERE child_id = ? ORDER BY purchased_at",
            (child_id,),
        ).fetchall()
        return {"items": [r["item_id"] for r in rows]}
    finally:
        conn.close()


@router.post("/children/{child_id}/shop")
def buy_shop_item(child_id: str, body: ShopIn, request: Request):
    """Record that a child bought a shop item. The XP deduction lives on
    the client (and is pushed via /progress); this only records ownership,
    idempotently."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        conn.execute(
            """INSERT INTO shop (child_id, item_id, purchased_at) VALUES (?, ?, ?)
               ON CONFLICT(child_id, item_id) DO NOTHING""",
            (child_id, body.item_id, time.time()),
        )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


@router.get("/children/{child_id}/mystery")
def get_mystery(child_id: str, request: Request):
    """The Mystery Box treasures a child has earned."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        rows = conn.execute(
            "SELECT item_id FROM mystery WHERE child_id = ? ORDER BY earned_at",
            (child_id,),
        ).fetchall()
        return {"items": [r["item_id"] for r in rows]}
    finally:
        conn.close()


@router.post("/children/{child_id}/mystery")
def earn_mystery_item(child_id: str, body: ShopIn, request: Request):
    """Record that a child earned a Mystery Box treasure. Idempotent."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        conn.execute(
            """INSERT INTO mystery (child_id, item_id, earned_at) VALUES (?, ?, ?)
               ON CONFLICT(child_id, item_id) DO NOTHING""",
            (child_id, body.item_id, time.time()),
        )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# Cross-device sync (added 2026-11-09). Every feature below used to live in
# the browser's localStorage only, so it vanished on a new device. Each
# endpoint follows the missions/shop/mystery pattern: GET pulls the
# server's copy, POST pushes the client's, and the client merges by
# union/max so neither side ever wipes the other. All values are
# validated — a forged request can't set a wild streak, a future date, or
# a negative count.
# ---------------------------------------------------------------------------

class StreakIn(BaseModel):
    count: int = Field(-1, ge=-1, le=3650)
    last_day: str = Field("", max_length=10)
    daily_done: str = Field("", max_length=10)
    daily_quiz_date: str = Field("", max_length=10)
    daily_quiz_count: int = Field(-1, ge=-1, le=100)


@router.get("/children/{child_id}/streak")
def get_streak(child_id: str, request: Request):
    """A child's streak + daily-challenge state."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        row = conn.execute(
            "SELECT count, last_day, daily_done, daily_quiz_date, daily_quiz_count "
            "FROM streaks WHERE child_id = ?",
            (child_id,),
        ).fetchone()
        if not row:
            return {"count": 0, "last_day": "", "daily_done": "",
                    "daily_quiz_date": "", "daily_quiz_count": 0}
        return {"count": row["count"], "last_day": row["last_day"],
                "daily_done": row["daily_done"],
                "daily_quiz_date": row["daily_quiz_date"],
                "daily_quiz_count": row["daily_quiz_count"]}
    finally:
        conn.close()


def _is_next_day(older_day: str, newer_day: str) -> bool:
    """True when newer_day is exactly 1 calendar day after older_day."""
    if not older_day or not newer_day or not _is_date(older_day) or not _is_date(newer_day):
        return False
    from datetime import datetime, timedelta
    try:
        d1 = datetime.strptime(older_day, "%Y-%m-%d")
        d2 = datetime.strptime(newer_day, "%Y-%m-%d")
        return (d2 - d1) == timedelta(days=1)
    except ValueError:
        return False


@router.post("/children/{child_id}/streak")
def save_streak(child_id: str, body: StreakIn, request: Request):
    """Save streak state. Merge rule: the row with the latest last_day
    wins; on a tie the higher count wins. If one side's last_day is the
    very next calendar day after the other's (e.g. device B finished
    today before syncing yesterday's streak from device A), continue
    the streak via max(newer_count, older_count + 1) instead of
    clobbering a consecutive streak back down to 1."""
    for d in (body.last_day, body.daily_done, body.daily_quiz_date):
        if d and not _is_date(d):
            raise HTTPException(status_code=422, detail="Dates must be YYYY-MM-DD")
    # Audit L8: a future-dated last_day used to win every merge
    # forever, freezing the streak. Clamp all three dates to today.
    _today = _today_eastern()
    body.last_day = min(body.last_day, _today) if body.last_day else body.last_day
    body.daily_done = min(body.daily_done, _today) if body.daily_done else body.daily_done
    body.daily_quiz_date = min(body.daily_quiz_date, _today) if body.daily_quiz_date else body.daily_quiz_date
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        row = conn.execute(
            "SELECT count, last_day, daily_done, daily_quiz_date, daily_quiz_count "
            "FROM streaks WHERE child_id = ?",
            (child_id,),
        ).fetchone()
        if row:
            count, last_day = row["count"], row["last_day"]
            incoming_count = max(body.count, 0)
            if body.last_day > last_day:
                if _is_next_day(last_day, body.last_day) and count > 0:
                    count = max(incoming_count, count + 1)
                else:
                    count = incoming_count
                last_day = body.last_day
            elif body.last_day == last_day:
                count = max(count, incoming_count)
            elif _is_next_day(body.last_day, last_day) and incoming_count > 0:
                # Incoming device had yesterday's streak while server already
                # recorded today with a lower count — rescue the consecutive streak.
                count = max(count, incoming_count + 1)
            daily_done = max(row["daily_done"], body.daily_done) if body.daily_done else row["daily_done"]
            if body.daily_quiz_date > row["daily_quiz_date"]:
                daily_quiz_date, daily_quiz_count = body.daily_quiz_date, max(body.daily_quiz_count, 0)
            elif body.daily_quiz_date == row["daily_quiz_date"]:
                daily_quiz_date = row["daily_quiz_date"]
                daily_quiz_count = max(row["daily_quiz_count"], body.daily_quiz_count, 0)
            else:
                daily_quiz_date, daily_quiz_count = row["daily_quiz_date"], row["daily_quiz_count"]
        else:
            count = max(body.count, 0)
            last_day = body.last_day
            daily_done = body.daily_done
            daily_quiz_date = body.daily_quiz_date
            daily_quiz_count = max(body.daily_quiz_count, 0)
        conn.execute(
            """INSERT INTO streaks (child_id, count, last_day, daily_done,
                   daily_quiz_date, daily_quiz_count, updated_at)
               VALUES (?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT(child_id) DO UPDATE SET
                 count = excluded.count, last_day = excluded.last_day,
                 daily_done = excluded.daily_done,
                 daily_quiz_date = excluded.daily_quiz_date,
                 daily_quiz_count = excluded.daily_quiz_count,
                 updated_at = excluded.updated_at""",
            (child_id, count, last_day, daily_done, daily_quiz_date, daily_quiz_count, time.time()),
        )
        conn.commit()
        return {"ok": True, "count": count, "last_day": last_day}
    finally:
        conn.close()


# --- Streak reminders: device tokens + the daily cron (2026-12-04) ---
# Device tokens: the parent's APNs token, registered by the iOS app
# (Push Notifications capability). The token is keyed to the parent,
# not the child — the reminder goes to the parent's phone.

_DEVICE_TOKEN_RE = re.compile(r"^[0-9a-fA-F]{64}$")


class DeviceTokenIn(BaseModel):
    token: str = Field("", max_length=64)
    sandbox: bool = False


@router.post("/device-token")
def register_device_token(body: DeviceTokenIn, request: Request):
    """Register (or refresh) the parent's APNs device token.

    Called by the iOS app when it receives a device token, and again
    when the parent turns streak reminders on. A token belongs to
    exactly one parent: registering it here removes it from any other
    parent (e.g. after a sign-out on a shared device).
    """
    token = body.token.strip().lower()
    if not _DEVICE_TOKEN_RE.match(token):
        raise HTTPException(status_code=422, detail="Invalid device token")
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        # One token, one parent.
        conn.execute("DELETE FROM device_tokens WHERE token = ?", (token,))
        conn.execute(
            """INSERT INTO device_tokens (parent_id, token, sandbox, updated_at)
               VALUES (?, ?, ?, ?)
               ON CONFLICT(parent_id, token) DO UPDATE SET
                 sandbox = excluded.sandbox, updated_at = excluded.updated_at""",
            (parent["id"], token, 1 if body.sandbox else 0, time.time()),
        )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


@router.delete("/device-token")
def unregister_device_token(request: Request, token: str = ""):
    """Remove a device token (or all of the parent's tokens).

    Called when the parent turns streak reminders off. A token with no
    parent stops receiving reminders. Sign-out unregisters tokens
    server-side, so the app does not need to call this on sign-out.
    """
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        if token:
            conn.execute(
                "DELETE FROM device_tokens WHERE parent_id = ? AND token = ?",
                (parent["id"], token.strip().lower()),
            )
        else:
            conn.execute(
                "DELETE FROM device_tokens WHERE parent_id = ?", (parent["id"],)
            )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


class GameNotifyIn(BaseModel):
    enabled: bool


@router.get("/game-notifications")
def get_game_notifications(request: Request):
    """Whether this parent opted into duel-game pushes (challenge /
    your-turn / result). The app reads it on sign-in so the toggle
    matches across devices. Defaults to off. `set` says whether the
    parent ever chose — the app defaults game notifications ON when
    notifications are already allowed and no choice was ever made,
    and must not mistake 'never set' for 'explicitly off'."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        row = conn.execute(
            "SELECT game_notify FROM parent_prefs WHERE parent_id = ?",
            (parent["id"],),
        ).fetchone()
        return {"enabled": bool(row["game_notify"]) if row else False,
                "set": row is not None}
    finally:
        conn.close()


@router.post("/game-notifications")
def set_game_notifications(body: GameNotifyIn, request: Request):
    """Opt this parent into (or out of) duel-game pushes. The device
    token itself is registered separately; this flag only decides
    whether game pushes are sent to it."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        conn.execute(
            """INSERT INTO parent_prefs (parent_id, game_notify) VALUES (?, ?)
               ON CONFLICT(parent_id) DO UPDATE SET game_notify = excluded.game_notify""",
            (parent["id"], 1 if body.enabled else 0),
        )
        conn.commit()
        return {"ok": True, "enabled": body.enabled}
    finally:
        conn.close()


@router.get("/streak-notifications")
def get_streak_notifications(request: Request):
    """Whether this parent opted into 7 PM streak reminder pushes."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        row = conn.execute(
            "SELECT streak_notify FROM parent_prefs WHERE parent_id = ?",
            (parent["id"],),
        ).fetchone()
        return {"enabled": bool(row["streak_notify"]) if row else True,
                "set": row is not None}
    finally:
        conn.close()


@router.post("/streak-notifications")
def set_streak_notifications(body: GameNotifyIn, request: Request):
    """Opt this parent into (or out of) 7 PM streak reminder pushes while
    allowing duel-game notifications to remain active independently."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        conn.execute(
            """INSERT INTO parent_prefs (parent_id, streak_notify) VALUES (?, ?)
               ON CONFLICT(parent_id) DO UPDATE SET streak_notify = excluded.streak_notify""",
            (parent["id"], 1 if body.enabled else 0),
        )
        conn.commit()
        return {"ok": True, "enabled": body.enabled}
    finally:
        conn.close()


class StreakReminderIn(BaseModel):
    force: bool = False


def _cron_secret_ok(request: Request) -> bool:
    """The shared secret for the admin cron endpoint. Fails closed when
    the STREAK_CRON_SECRET env var is not set."""
    expected = os.environ.get("STREAK_CRON_SECRET", "")
    if not expected:
        return False
    return secrets.compare_digest(request.headers.get("x-cron-secret", ""), expected)


@admin_router.post("/streak-reminders")
def run_streak_reminders(body: StreakReminderIn, request: Request):
    """Send today's streak reminders (7 PM Eastern, once per child).

    A child is at risk when their streak is live (count > 0) and their
    last active day was yesterday — they practiced yesterday, not
    today, so the streak breaks if they skip today. The reminder goes
    to the parent's registered devices, at most once per child per day.
    The 7 PM gate keeps an off-schedule call a no-op; force=true is
    the manual test trigger.
    """
    if not _cron_secret_ok(request):
        raise HTTPException(status_code=401, detail="Bad cron secret")
    from datetime import datetime, timedelta

    now_et = datetime.now(_EASTERN)
    today = now_et.strftime("%Y-%m-%d")
    yesterday = (now_et - timedelta(days=1)).strftime("%Y-%m-%d")
    if not body.force and not (19 <= now_et.hour < 23):
        return {"ok": True, "skipped": "outside 7-11pm ET window",
                "hour": now_et.hour}
    conn = _db()
    try:
        rows = conn.execute(
            """SELECT c.id AS child_id, c.name AS name, c.parent_id AS parent_id,
                      s.count AS streak_count
               FROM children c JOIN streaks s ON s.child_id = c.id
               WHERE s.count > 0 AND s.last_day = ? AND s.daily_done != ?""",
            (yesterday, today),
        ).fetchall()
        sent, already, no_token = 0, 0, 0
        errors = []
        for r in rows:
            pref = conn.execute(
                "SELECT streak_notify FROM parent_prefs WHERE parent_id = ?",
                (r["parent_id"],),
            ).fetchone()
            if pref is not None and not bool(pref["streak_notify"]):
                continue
            logged = conn.execute(
                "SELECT 1 FROM reminder_log WHERE child_id = ? AND day = ?",
                (r["child_id"], today),
            ).fetchone()
            if logged:
                already += 1
                continue
            tokens = conn.execute(
                "SELECT token, sandbox FROM device_tokens WHERE parent_id = ?",
                (r["parent_id"],),
            ).fetchall()
            if not tokens:
                no_token += 1
                continue
            text = (
                f"{r['name']}'s {r['streak_count']}-day streak is at risk — "
                "they haven't practiced today yet"
            )
            attempted = False
            for t in tokens:
                try:
                    res = send_push(t["token"], bool(t["sandbox"]), "Ghar", text)
                except Exception as e:  # APNs down / misconfigured: log, move on
                    errors.append(f"{r['child_id']}: {type(e).__name__}: {e}")
                    continue
                attempted = True
                if res.get("dead"):
                    conn.execute(
                        "DELETE FROM device_tokens WHERE token = ?", (t["token"],)
                    )
            if attempted:
                conn.execute(
                    "INSERT OR IGNORE INTO reminder_log (child_id, day, sent_at) VALUES (?, ?, ?)",
                    (r["child_id"], today, time.time()),
                )
                sent += 1
        conn.commit()
        return {"ok": True, "sent": sent, "already_sent": already,
                "no_token": no_token, "errors": errors}
    finally:
        conn.close()


def start_streak_reminder_thread() -> None:
    """Fire streak reminders from inside the always-on backend.

    GitHub Actions scheduled runs proved 4-14 hours late (Dec 12
    check), and the endpoint's evening gate rejected every one, so
    no reminder ever sent. This thread checks every minute and runs
    the same send path once per evening from 19:07 ET, with
    same-evening catch-up if the machine restarts after 19:07.
    reminder_log still dedups per child per day, so the GitHub cron
    and this thread can never double-send.
    """
    import threading

    def _loop() -> None:
        from datetime import datetime
        last_fired_day = ""
        while True:
            try:
                now_et = datetime.now(_EASTERN)
                today = now_et.strftime("%Y-%m-%d")
                if (last_fired_day != today
                        and (now_et.hour, now_et.minute) >= (19, 7)
                        and now_et.hour < 23):
                    last_fired_day = today
                    # Reuse the endpoint body with a synthetic request
                    # whose secret check passes via the env secret.
                    secret = os.environ.get("STREAK_CRON_SECRET", "")
                    if secret:
                        class _Req:
                            headers = {"x-cron-secret": secret}
                        result = run_streak_reminders(
                            StreakReminderIn(force=False), _Req())  # type: ignore[arg-type]
                        print(f"[streak-reminders] {result}")
                    else:
                        print("[streak-reminders] STREAK_CRON_SECRET unset, skipped")
            except Exception as e:  # never let the thread die
                print(f"[streak-reminders] error: {type(e).__name__}: {e}")
            time.sleep(60)

    threading.Thread(target=_loop, daemon=True,
                     name="streak-reminders").start()


class MapIn(BaseModel):
    place_id: str = Field("", max_length=60)
    explorer_awarded: bool = False


@router.get("/children/{child_id}/map")
def get_map(child_id: str, request: Request):
    """The Danfe map: places found + whether the Explorer badge was granted."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        rows = conn.execute(
            "SELECT place_id FROM map_found WHERE child_id = ? ORDER BY found_at",
            (child_id,),
        ).fetchall()
        state = conn.execute(
            "SELECT explorer_awarded FROM map_state WHERE child_id = ?", (child_id,)
        ).fetchone()
        return {"found": [r["place_id"] for r in rows],
                "explorer_awarded": bool(state["explorer_awarded"]) if state else False}
    finally:
        conn.close()


@router.post("/children/{child_id}/map")
def save_map(child_id: str, body: MapIn, request: Request):
    """Record a found place (idempotent — finding it twice pays once)
    and/or mark the Explorer badge granted. The +5 XP itself is pushed
    via /progress as usual; this only records the found set so a second
    device can't re-earn it."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        if body.place_id:
            conn.execute(
                """INSERT INTO map_found (child_id, place_id, found_at) VALUES (?, ?, ?)
                   ON CONFLICT(child_id, place_id) DO NOTHING""",
                (child_id, body.place_id, time.time()),
            )
        if body.explorer_awarded:
            conn.execute(
                """INSERT INTO map_state (child_id, explorer_awarded, updated_at)
                   VALUES (?, 1, ?)
                   ON CONFLICT(child_id) DO UPDATE SET
                     explorer_awarded = 1, updated_at = excluded.updated_at""",
                (child_id, time.time()),
            )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


class DeckRewardIn(BaseModel):
    deck_id: str = Field(..., min_length=1, max_length=60)


@router.get("/children/{child_id}/deck-rewards")
def get_deck_rewards(child_id: str, request: Request):
    """Which decks already paid their +25 completion XP."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        rows = conn.execute(
            "SELECT deck_id FROM deck_rewards WHERE child_id = ? ORDER BY awarded_at",
            (child_id,),
        ).fetchall()
        return {"rewarded": [r["deck_id"] for r in rows]}
    finally:
        conn.close()


@router.post("/children/{child_id}/deck-rewards")
def save_deck_reward(child_id: str, body: DeckRewardIn, request: Request):
    """Record that a deck paid its +25. Idempotent — a second device
    opening the same finished deck sees it here and does not re-pay."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        conn.execute(
            """INSERT INTO deck_rewards (child_id, deck_id, awarded_at) VALUES (?, ?, ?)
               ON CONFLICT(child_id, deck_id) DO NOTHING""",
            (child_id, body.deck_id, time.time()),
        )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


class WritingIn(BaseModel):
    word_id: str = Field("", max_length=60)
    status: str = Field("", max_length=10)
    trace_xp: str = Field("", max_length=60)
    section: str = Field("", max_length=60)
    boxes: int = Field(-1, ge=-1, le=5)


@router.get("/children/{child_id}/writing")
def get_writing(child_id: str, request: Request):
    """Trace / Try-It writing state: traced words, passed words, which
    words already paid their +2 Trace XP, which sections already paid
    their Mystery Box, and the unopened box count."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        rows = conn.execute(
            "SELECT word_id, status FROM writing WHERE child_id = ?", (child_id,)
        ).fetchall()
        traced = sorted(r["word_id"] for r in rows if r["status"] == "traced")
        done = sorted(r["word_id"] for r in rows if r["status"] == "done")
        xp = conn.execute(
            "SELECT word_id FROM trace_xp WHERE child_id = ?", (child_id,)
        ).fetchall()
        boxes = conn.execute(
            "SELECT section FROM writing_boxes WHERE child_id = ?", (child_id,)
        ).fetchall()
        state = conn.execute(
            "SELECT boxes FROM writing_state WHERE child_id = ?", (child_id,)
        ).fetchone()
        return {"traced": traced, "done": done,
                "tracexp": sorted(r["word_id"] for r in xp),
                "boxes_granted": sorted(r["section"] for r in boxes),
                "boxes": state["boxes"] if state else 0}
    finally:
        conn.close()


@router.post("/children/{child_id}/writing")
def save_writing(child_id: str, body: WritingIn, request: Request):
    """Save writing progress. A word's status only moves forward
    (traced -> done, never back). A section's box is granted once.
    The box count is a max-merge (a stale device can't lower it).
    trace_xp records the +2 Trace XP separately, because a word that was
    traced AND Try-It-passed has status 'done' — without this, a new
    device couldn't tell its +2 was already paid."""
    if body.status and body.status not in ("traced", "done"):
        raise HTTPException(status_code=422, detail="status must be traced or done")
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        if body.word_id and body.status:
            existing = conn.execute(
                "SELECT status FROM writing WHERE child_id = ? AND word_id = ?",
                (child_id, body.word_id),
            ).fetchone()
            if existing and existing["status"] == "done" and body.status == "traced":
                pass  # done outranks traced — keep the better status
            else:
                conn.execute(
                    """INSERT INTO writing (child_id, word_id, status, updated_at)
                       VALUES (?, ?, ?, ?)
                       ON CONFLICT(child_id, word_id) DO UPDATE SET
                         status = excluded.status, updated_at = excluded.updated_at""",
                    (child_id, body.word_id, body.status, time.time()),
                )
        if body.trace_xp:
            conn.execute(
                """INSERT INTO trace_xp (child_id, word_id, paid_at) VALUES (?, ?, ?)
                   ON CONFLICT(child_id, word_id) DO NOTHING""",
                (child_id, body.trace_xp, time.time()),
            )
        if body.section:
            conn.execute(
                """INSERT INTO writing_boxes (child_id, section, granted_at) VALUES (?, ?, ?)
                   ON CONFLICT(child_id, section) DO NOTHING""",
                (child_id, body.section, time.time()),
            )
        if body.boxes >= 0:
            cur = conn.execute(
                "SELECT boxes FROM writing_state WHERE child_id = ?", (child_id,)
            ).fetchone()
            merged = max(body.boxes, cur["boxes"] if cur else 0)
            conn.execute(
                """INSERT INTO writing_state (child_id, boxes, updated_at) VALUES (?, ?, ?)
                   ON CONFLICT(child_id) DO UPDATE SET
                     boxes = excluded.boxes, updated_at = excluded.updated_at""",
                (child_id, merged, time.time()),
            )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


class SugaIn(BaseModel):
    word_id: str = Field("", max_length=60)
    fed_date: str = Field("", max_length=10)
    fed_count: int = Field(-1, ge=-1, le=100000)
    # Suga's name (rename). Empty means "not sent" — never blanks the name.
    name: str = Field("", max_length=60)


@router.get("/children/{child_id}/suga")
def get_suga(child_id: str, request: Request):
    """Suga the parrot: words the child taught him, the last day he was
    fed, the lifetime "Fed N times" count, and his name."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        rows = conn.execute(
            "SELECT word_id FROM suga_taught WHERE child_id = ? ORDER BY taught_at",
            (child_id,),
        ).fetchall()
        state = conn.execute(
            "SELECT fed_date, fed_count, name FROM suga_state WHERE child_id = ?", (child_id,)
        ).fetchone()
        return {"taught": [r["word_id"] for r in rows],
                "fed_date": state["fed_date"] if state else "",
                "fed_count": state["fed_count"] if state else 0,
                "name": state["name"] if state else ""}
    finally:
        conn.close()


@router.post("/children/{child_id}/suga")
def save_suga(child_id: str, body: SugaIn, request: Request):
    """Teach Suga a word (idempotent) and/or record the day he was fed
    and the lifetime fed count (max-merged), and/or rename him
    (last-writer-wins — only a non-empty name overwrites)."""
    if body.fed_date and not _is_date(body.fed_date):
        raise HTTPException(status_code=422, detail="fed_date must be YYYY-MM-DD")
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        if body.word_id:
            conn.execute(
                """INSERT INTO suga_taught (child_id, word_id, taught_at) VALUES (?, ?, ?)
                   ON CONFLICT(child_id, word_id) DO NOTHING""",
                (child_id, body.word_id, time.time()),
            )
        # A rename-only POST sends neither a fed date nor a count, so the
        # name is its own trigger for the upsert. Name is last-writer-wins
        # (only a non-empty name overwrites — a feed-only POST must not
        # blank it).
        if body.fed_date or body.fed_count >= 0 or body.name:
            cur = conn.execute(
                "SELECT fed_date, fed_count, name FROM suga_state WHERE child_id = ?", (child_id,)
            ).fetchone()
            merged_date = body.fed_date
            merged_count = max(body.fed_count, 0)
            merged_name = body.name.strip()
            if cur:
                merged_date = max(body.fed_date, cur["fed_date"]) if body.fed_date else cur["fed_date"]
                merged_count = max(body.fed_count, cur["fed_count"], 0)
                if not merged_name:
                    merged_name = cur["name"] or ""
            conn.execute(
                """INSERT INTO suga_state (child_id, fed_date, fed_count, name, updated_at)
                   VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT(child_id) DO UPDATE SET
                     fed_date = excluded.fed_date, fed_count = excluded.fed_count,
                     name = excluded.name, updated_at = excluded.updated_at""",
                (child_id, merged_date, merged_count, merged_name, time.time()),
            )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


class MyGharIn(BaseModel):
    dog_name: str = Field("", max_length=60)
    house_name: str = Field("", max_length=60)
    layout_json: str = Field("", max_length=5000)
    # Bones (dog growth, monotonic) and the free-decoration count (first
    # 3 shop items free). Optional: absent means "not sent" — the server
    # keeps its value. When sent, both max-merge, so a stale device can
    # never lower them.
    bones: Optional[int] = Field(None, ge=0, le=1000000)
    free_used: Optional[int] = Field(None, ge=0, le=100)
    # DecoSet bonuses awarded (JSON list of set ids, union-merged),
    # the dog's claimed level-up stage ("0"/"1"/"2", max-merged),
    # and decorations put away in storage (JSON {"ids": [...],
    # "updated": ts}, latest-writer-wins). Optional: absent means
    # "not sent" — the server keeps its value.
    set_bonuses_json: Optional[str] = Field(None, max_length=1000)
    level_claimed_json: Optional[str] = Field(None, max_length=10)
    stored_json: Optional[str] = Field(None, max_length=5000)


@router.get("/children/{child_id}/myghar")
def get_myghar(child_id: str, request: Request):
    """My Ghar personalisation: the dog's name, the house name, the room
    layout, bones (dog growth) and the free-decoration count. (Shop items
    + treasures sync via /shop and /mystery.)"""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        row = conn.execute(
            "SELECT dog_name, house_name, layout_json, bones, free_used, set_bonuses_json, level_claimed_json, stored_json FROM myghar WHERE child_id = ?",
            (child_id,),
        ).fetchone()
        if not row:
            return {"dog_name": "", "house_name": "", "layout": {}, "bones": 0, "free_used": 0,
                    "set_bonuses_json": "[]", "level_claimed_json": "0", "stored_json": "{}"}
        try:
            layout = json.loads(row["layout_json"] or "{}")
        except (ValueError, TypeError):
            layout = {}
        return {"dog_name": row["dog_name"], "house_name": row["house_name"],
                "layout": layout if isinstance(layout, dict) else {},
                "bones": row["bones"] or 0, "free_used": row["free_used"] or 0,
                "set_bonuses_json": row["set_bonuses_json"] or "[]",
                "level_claimed_json": row["level_claimed_json"] or "0",
                "stored_json": row["stored_json"] or "{}"}
    finally:
        conn.close()


@router.post("/children/{child_id}/myghar")
def save_myghar(child_id: str, body: MyGharIn, request: Request):
    """Save My Ghar personalisation. Only the fields the client sends are
    updated, so a device that only renamed the dog can't wipe the layout."""
    if body.layout_json:
        try:
            parsed = json.loads(body.layout_json)
            if not isinstance(parsed, dict):
                raise ValueError("layout must be an object")
        except (ValueError, TypeError):
            raise HTTPException(status_code=422, detail="layout_json must be a JSON object")
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        row = conn.execute(
            "SELECT dog_name, house_name, layout_json, bones, free_used, set_bonuses_json, level_claimed_json, stored_json FROM myghar WHERE child_id = ?",
            (child_id,),
        ).fetchone()
        dog_name = body.dog_name if body.dog_name else (row["dog_name"] if row else "")
        house_name = body.house_name if body.house_name else (row["house_name"] if row else "")
        layout_json = body.layout_json if body.layout_json else (row["layout_json"] if row else "{}")
        # Bones + free count max-merge (never decrease); absent means keep.
        row_bones = (row["bones"] or 0) if row else 0
        row_free = (row["free_used"] or 0) if row else 0
        bones = max(body.bones, row_bones) if body.bones is not None else row_bones
        free_used = max(body.free_used, row_free) if body.free_used is not None else row_free
        # Audit L8: bones are earned 1:1 with XP, so they can never
        # legitimately pass the child's lifetime XP total - a forged
        # save used to grow the dog to full size in one call. The
        # server's existing value is never lowered by the clamp.
        child_row = conn.execute("SELECT xp FROM children WHERE id = ?",
                                 (child_id,)).fetchone()
        lifetime_xp = (child_row["xp"] or 0) if child_row else 0
        bones = min(bones, max(lifetime_xp, row_bones))
        free_used = min(free_used, 16)
        # DecoSet bonuses: union-merge (once awarded, stays awarded).
        # Level-up claims: max-merge (highest claimed stage wins).
        # Stored decorations: latest-writer-wins by the "updated" stamp.
        # Absent means keep the server's value.
        def _parse_list(raw):
            try:
                v = json.loads(raw or "[]")
                return v if isinstance(v, list) else []
            except (ValueError, TypeError):
                return []
        def _parse_obj(raw):
            try:
                v = json.loads(raw or "{}")
                return v if isinstance(v, dict) else {}
            except (ValueError, TypeError):
                return {}
        row_bonuses = _parse_list(row["set_bonuses_json"]) if row else []
        if body.set_bonuses_json is not None:
            merged_bonuses = sorted(set(row_bonuses) | set(_parse_list(body.set_bonuses_json)))
        else:
            merged_bonuses = row_bonuses
        set_bonuses_json = json.dumps(merged_bonuses)
        try:
            row_level = int(row["level_claimed_json"] or "0") if row else 0
        except (ValueError, TypeError):
            row_level = 0
        if body.level_claimed_json is not None:
            try:
                sent_level = int(body.level_claimed_json or "0")
            except (ValueError, TypeError):
                sent_level = row_level
            level_claimed = max(sent_level, row_level)
        else:
            level_claimed = row_level
        level_claimed_json = str(level_claimed)
        row_stored = _parse_obj(row["stored_json"]) if row else {}
        if body.stored_json is not None:
            sent_stored = _parse_obj(body.stored_json)
            try:
                sent_updated = float(sent_stored.get("updated", 0) or 0)
            except (ValueError, TypeError):
                sent_updated = 0
            try:
                row_updated = float(row_stored.get("updated", 0) or 0)
            except (ValueError, TypeError):
                row_updated = 0
            stored = sent_stored if sent_updated >= row_updated else row_stored
        else:
            stored = row_stored
        stored_json = json.dumps(stored)
        conn.execute(
            """INSERT INTO myghar (child_id, dog_name, house_name, layout_json, bones, free_used, set_bonuses_json, level_claimed_json, stored_json, updated_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT(child_id) DO UPDATE SET
                 dog_name = excluded.dog_name, house_name = excluded.house_name,
                 layout_json = excluded.layout_json, bones = excluded.bones,
                 free_used = excluded.free_used, set_bonuses_json = excluded.set_bonuses_json,
                 level_claimed_json = excluded.level_claimed_json, stored_json = excluded.stored_json,
                 updated_at = excluded.updated_at""",
            (child_id, dog_name, house_name, layout_json, bones, free_used, set_bonuses_json, level_claimed_json, stored_json, time.time()),
        )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


GAMES = ("balloon", "baghchal", "chess", "memory", "scramble", "fetch", "places", "househunt", "suga_talk", "shaky")


class GameIn(BaseModel):
    game: str = Field(..., min_length=1, max_length=20)
    day: str = Field("", max_length=10)
    paid: int = Field(-1, ge=-1, le=100)
    xp_today: int = Field(-1, ge=-1, le=1000)
    best: int = Field(-1, ge=-1, le=1000000)
    difficulty: str = Field("", max_length=20)


@router.get("/children/{child_id}/games")
def get_games(child_id: str, request: Request):
    """All games' daily caps + best scores for a child. `best` holds the
    single overall best per game (e.g. Balloon Pop); `best_by_diff`
    holds the per-difficulty bests (Memory, Scramble)."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        daily = conn.execute(
            "SELECT game, day, paid, xp_today FROM game_daily WHERE child_id = ? ORDER BY day ASC",
            (child_id,),
        ).fetchall()
        best = conn.execute(
            "SELECT game, difficulty, best FROM game_best WHERE child_id = ?", (child_id,)
        ).fetchall()
        overall = {}
        by_diff = {}
        for r in best:
            if r["difficulty"] == "overall":
                overall[r["game"]] = r["best"]
            else:
                by_diff.setdefault(r["game"], {})[r["difficulty"]] = r["best"]
        return {
            "daily": {r["game"]: {"day": r["day"], "paid": r["paid"],
                                  "xp_today": r["xp_today"]} for r in daily},
            "best": overall,
            "best_by_diff": by_diff,
        }
    finally:
        conn.close()


@router.post("/children/{child_id}/games")
def save_game(child_id: str, body: GameIn, request: Request):
    """Save one game's daily cap and/or best score. Daily state follows
    the latest day (a new day resets the counters); on the same day the
    higher paid / xp_today wins. Best is a max-merge, except Memory,
    whose best is fewest moves (min-merge). A difficulty (easy/med/hard)
    stores a per-difficulty best; without one the overall best is set.
    The XP itself is still validated by /progress, so this can never
    mint XP on its own.

    Day canonicalization (audit #8, 2026-12-04): the day is ALWAYS the
    server's Eastern date (America/New_York), never the client-sent
    day. The web used to send UTC days and the app sends Eastern days,
    so the same evening was stored under two different date keys and
    the caps never merged — a child could collect a full daily cap on
    both surfaces. The website now computes its day in Eastern too, so
    client and server agree; the server still wins if they ever differ.
    """
    if body.game not in GAMES:
        raise HTTPException(status_code=422, detail="Unknown game")
    if body.day and not _is_date(body.day):
        raise HTTPException(status_code=422, detail="day must be YYYY-MM-DD")
    if body.difficulty and body.difficulty not in ("easy", "med", "hard"):
        raise HTTPException(status_code=422, detail="Unknown difficulty")
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        if body.day:
            # Canonical Eastern day (audit #8) — ignore the client-sent
            # day value; the format was already validated above.
            day = _today_eastern()
            row = conn.execute(
                "SELECT day, paid, xp_today FROM game_daily WHERE child_id = ? AND game = ? AND day = ?",
                (child_id, body.game, day),
            ).fetchone()
            if row and row["day"] == day:
                paid = max(row["paid"], body.paid, 0)
                xp_today = max(row["xp_today"], body.xp_today, 0)
            else:
                paid = max(body.paid, 0)
                xp_today = max(body.xp_today, 0)
            conn.execute(
                """INSERT INTO game_daily (child_id, game, day, paid, xp_today, updated_at)
                   VALUES (?, ?, ?, ?, ?, ?)
                   ON CONFLICT(child_id, game, day) DO UPDATE SET
                     paid = excluded.paid, xp_today = excluded.xp_today,
                     updated_at = excluded.updated_at""",
                (child_id, body.game, day, paid, xp_today, time.time()),
            )
        if body.best >= 0:
            diff = body.difficulty or "overall"
            cur = conn.execute(
                "SELECT best FROM game_best WHERE child_id = ? AND game = ? AND difficulty = ?",
                (child_id, body.game, diff),
            ).fetchone()
            if body.game == "memory" and cur:
                # Memory's best is fewest moves — lower wins.
                merged = min(body.best, cur["best"])
            else:
                merged = max(body.best, cur["best"] if cur else 0)
            conn.execute(
                """INSERT INTO game_best (child_id, game, difficulty, best, updated_at)
                   VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT(child_id, game, difficulty) DO UPDATE SET
                     best = excluded.best, updated_at = excluded.updated_at""",
                (child_id, body.game, diff, merged, time.time()),
            )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


class ShakyWordEntryIn(BaseModel):
    word_id: str = Field(..., min_length=1, max_length=80)
    misses: int = Field(0, ge=0, le=999)
    updated_at: float = Field(0.0, ge=0.0)


class ShakyWordsIn(BaseModel):
    words: list[ShakyWordEntryIn] = Field(default_factory=list, max_length=500)
    # Convenience single-word fields so website/simple callers can POST one word.
    word_id: str = Field("", max_length=80)
    misses: int = Field(-1, ge=-1, le=999)
    updated_at: float = Field(0.0, ge=0.0)


def _shaky_words_payload(conn, child_id: str) -> dict:
    rows = conn.execute(
        "SELECT word_id, misses, updated_at FROM quiz_missed WHERE child_id = ?",
        (child_id,),
    ).fetchall()
    missed = {r["word_id"]: r["misses"] for r in rows if r["misses"] > 0}
    entries = [
        {"word_id": r["word_id"], "misses": r["misses"], "updated_at": r["updated_at"]}
        for r in rows
    ]
    return {"missed": missed, "entries": entries}


@router.get("/children/{child_id}/shaky-words")
def get_shaky_words(child_id: str, request: Request):
    """A child's shaky (missed) quiz words, with per-word timestamps &
    zero-miss tombstones so mastering a word syncs cleanly across devices."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        return _shaky_words_payload(conn, child_id)
    finally:
        conn.close()


@router.post("/children/{child_id}/shaky-words")
def save_shaky_words(child_id: str, body: ShakyWordsIn, request: Request):
    """Merge shaky words using per-word latest updated_at (last-write-wins),
    clamping future timestamps so a skewed device clock can't lock a word."""
    now = time.time()
    max_ts = now + 60.0
    items = list(body.words)
    if body.word_id and body.misses >= 0:
        items.append(
            ShakyWordEntryIn(
                word_id=body.word_id,
                misses=body.misses,
                updated_at=body.updated_at or now,
            )
        )
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        for item in items:
            wid = item.word_id.strip()
            if not wid:
                continue
            ts = min(item.updated_at if item.updated_at > 0 else now, max_ts)
            existing = conn.execute(
                "SELECT misses, updated_at FROM quiz_missed WHERE child_id = ? AND word_id = ?",
                (child_id, wid),
            ).fetchone()
            if existing is None or ts > existing["updated_at"] or (
                ts == existing["updated_at"] and item.misses != existing["misses"]
            ):
                conn.execute(
                    """INSERT INTO quiz_missed (child_id, word_id, misses, updated_at)
                       VALUES (?, ?, ?, ?)
                       ON CONFLICT(child_id, word_id) DO UPDATE SET
                         misses = excluded.misses,
                         updated_at = excluded.updated_at""",
                    (child_id, wid, item.misses, ts),
                )
        conn.commit()
        payload = _shaky_words_payload(conn, child_id)
        payload["ok"] = True
        return payload
    finally:
        conn.close()


class QuizStatsIn(BaseModel):
    streak_best: int = Field(-1, ge=-1, le=100000)
    correct_total: int = Field(-1, ge=-1, le=100000)
    # Per-day tallies for the learning recap (2026-11-17). The -1
    # sentinel means "not reported" — the lifetime save proceeds
    # exactly as before for clients that send nothing new.
    day: str = Field("", max_length=10)
    correct_today: int = Field(-1, ge=-1, le=100000)
    attempted_today: int = Field(-1, ge=-1, le=100000)


@router.get("/children/{child_id}/quiz-stats")
def get_quiz_stats(child_id: str, request: Request):
    """A child's quiz stats: best streak + total correct answers, plus
    today's per-day tallies (2026-11-17) when the client has reported
    any — `today` is additive; older readers simply ignore it."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        row = conn.execute(
            "SELECT streak_best, correct_total FROM quiz_stats WHERE child_id = ?",
            (child_id,),
        ).fetchone()
        today = _today_eastern()
        qd = conn.execute(
            "SELECT correct, attempted FROM quiz_daily WHERE child_id = ? AND day = ?",
            (child_id, today),
        ).fetchone()
        return {
            "streak_best": row["streak_best"] if row else 0,
            "correct_total": row["correct_total"] if row else 0,
            "today": {
                "day": today,
                "correct": qd["correct"] if qd else 0,
                "attempted": qd["attempted"] if qd else 0,
            },
        }
    finally:
        conn.close()


@router.post("/children/{child_id}/quiz-stats")
def save_quiz_stats(child_id: str, body: QuizStatsIn, request: Request):
    """Save quiz stats. Both counters are max-merges — a stale device
    can never lower them."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        row = conn.execute(
            "SELECT streak_best, correct_total FROM quiz_stats WHERE child_id = ?",
            (child_id,),
        ).fetchone()
        streak_best = max(body.streak_best, row["streak_best"] if row else 0, 0)
        correct_total = max(body.correct_total, row["correct_total"] if row else 0, 0)
        conn.execute(
            """INSERT INTO quiz_stats (child_id, streak_best, correct_total, updated_at)
               VALUES (?, ?, ?, ?)
               ON CONFLICT(child_id) DO UPDATE SET
                 streak_best = excluded.streak_best,
                 correct_total = excluded.correct_total,
                 updated_at = excluded.updated_at""",
            (child_id, streak_best, correct_total, time.time()),
        )
        # Per-day tallies (2026-11-17): accepted only when the day is
        # well-formed, not in the future, and at most a day stale — a
        # skewed device clock can lose its own tally but can never
        # break the lifetime save above or plant a fake day.
        if body.day and _is_date(body.day) and (
            body.correct_today >= 0 or body.attempted_today >= 0
        ):
            from datetime import datetime, timedelta

            today = _today_eastern()
            earliest = (
                datetime.strptime(today, "%Y-%m-%d") - timedelta(days=1)
            ).strftime("%Y-%m-%d")
            if earliest <= body.day <= today:
                qrow = conn.execute(
                    "SELECT correct, attempted FROM quiz_daily"
                    " WHERE child_id = ? AND day = ?",
                    (child_id, body.day),
                ).fetchone()
                conn.execute(
                    """INSERT INTO quiz_daily (child_id, day, correct, attempted, updated_at)
                       VALUES (?, ?, ?, ?, ?)
                       ON CONFLICT(child_id, day) DO UPDATE SET
                         correct = excluded.correct,
                         attempted = excluded.attempted,
                         updated_at = excluded.updated_at""",
                    (
                        child_id,
                        body.day,
                        max(body.correct_today, qrow["correct"] if qrow else 0, 0),
                        max(body.attempted_today, qrow["attempted"] if qrow else 0, 0),
                        time.time(),
                    ),
                )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


def _day_bounds(day: str):
    """Epoch (start, end) of an Eastern calendar day, for the REAL
    timestamp columns (deck_rewards.awarded_at, map_found.found_at,
    missions.updated_at, progress.updated_at)."""
    from datetime import datetime, timedelta

    start = datetime.strptime(day, "%Y-%m-%d").replace(tzinfo=_EASTERN)
    return start.timestamp(), (start + timedelta(days=1)).timestamp()


def child_day_activity(conn, child_id: str, day: str) -> dict:
    """Everything Ghar recorded for one child on one Eastern day —
    the raw material for the parent dashboard's Today summary and for
    Bhunte's "what did I learn today?" recap (2026-11-17). Structured
    data only; callers render the names. Every value comes from the
    child's own synced rows — nothing is inferred or estimated."""
    start, end = _day_bounds(day)
    xp = conn.execute(
        "SELECT gained FROM xp_daily WHERE child_id = ? AND day = ?",
        (child_id, day),
    ).fetchone()
    decks_done = [
        r["deck_id"]
        for r in conn.execute(
            "SELECT deck_id FROM deck_rewards WHERE child_id = ?"
            " AND awarded_at >= ? AND awarded_at < ? ORDER BY awarded_at",
            (child_id, start, end),
        ).fetchall()
    ]
    practiced = []
    for r in conn.execute(
        "SELECT deck_id, heard_json FROM progress WHERE child_id = ?"
        " AND updated_at >= ? AND updated_at < ?",
        (child_id, start, end),
    ).fetchall():
        try:
            heard = len(json.loads(r["heard_json"] or "[]"))
        except Exception:
            heard = 0
        practiced.append({"deck_id": r["deck_id"], "heard_total": heard})
    games = [
        {"game": r["game"], "paid": r["paid"], "xp_today": r["xp_today"]}
        for r in conn.execute(
            "SELECT game, paid, xp_today FROM game_daily"
            " WHERE child_id = ? AND day = ?",
            (child_id, day),
        ).fetchall()
    ]
    quiz = conn.execute(
        "SELECT correct, attempted FROM quiz_daily WHERE child_id = ? AND day = ?",
        (child_id, day),
    ).fetchone()
    missions_done = [
        r["mission_id"]
        for r in conn.execute(
            "SELECT mission_id FROM missions WHERE child_id = ? AND status != ''"
            " AND updated_at >= ? AND updated_at < ?",
            (child_id, start, end),
        ).fetchall()
    ]
    places = [
        r["place_id"]
        for r in conn.execute(
            "SELECT place_id FROM map_found WHERE child_id = ?"
            " AND found_at >= ? AND found_at < ? ORDER BY found_at",
            (child_id, start, end),
        ).fetchall()
    ]
    streak = conn.execute(
        "SELECT count, daily_quiz_date FROM streaks WHERE child_id = ?",
        (child_id,),
    ).fetchone()
    asks = conn.execute(
        "SELECT COUNT(*) AS n FROM ask_log"
        " WHERE child_id = ? AND day = ? AND answer != ''",
        (child_id, day),
    ).fetchone()
    return {
        "day": day,
        "xp_gained": xp["gained"] if xp else 0,
        "decks_completed": decks_done,
        "decks_practiced": practiced,
        "games": games,
        "quiz_correct": quiz["correct"] if quiz else 0,
        "quiz_attempted": quiz["attempted"] if quiz else 0,
        "missions_done": missions_done,
        "map_places_found": places,
        "streak_count": streak["count"] if streak else 0,
        "daily_quiz_done": bool(streak and streak["daily_quiz_date"] == day),
        "ask_count": asks["n"] if asks else 0,
    }


@router.get("/children/{child_id}/today")
def get_today(child_id: str, request: Request):
    """One child's current Eastern day, structured (2026-11-17). The
    dashboard reads it through /me/overview; Bhunte's recap is built
    from the same helper, so the two can never disagree."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        return child_day_activity(conn, child_id, _today_eastern())
    finally:
        conn.close()


class LeaderboardIdentityIn(BaseModel):
    group_code: str = Field("", max_length=20)
    nickname: str = Field("", max_length=20)
    group_name: str = Field("", max_length=60)


@router.get("/children/{child_id}/leaderboard-identity")
def get_leaderboard_identity(child_id: str, request: Request):
    """Which nickname + group code this child uses on the leaderboard,
    so a new device reconnects to the same score."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        row = conn.execute(
            "SELECT group_code, nickname, group_name FROM leaderboard_identity WHERE child_id = ?",
            (child_id,),
        ).fetchone()
        if not row:
            return {"group_code": "", "nickname": "", "group_name": ""}
        return {"group_code": row["group_code"], "nickname": row["nickname"],
                "group_name": row["group_name"]}
    finally:
        conn.close()


@router.post("/children/{child_id}/leaderboard-identity")
def save_leaderboard_identity(child_id: str, body: LeaderboardIdentityIn, request: Request):
    """Save the child's leaderboard nickname + group. Only the fields
    sent are updated."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        row = conn.execute(
            "SELECT group_code, nickname, group_name FROM leaderboard_identity WHERE child_id = ?",
            (child_id,),
        ).fetchone()
        group_code = body.group_code.strip().upper() if body.group_code else (row["group_code"] if row else "")
        nickname = body.nickname.strip() if body.nickname else (row["nickname"] if row else "")
        group_name = body.group_name.strip() if body.group_name else (row["group_name"] if row else "")
        if group_code and not nickname:
            raise HTTPException(status_code=422, detail="Pick a nickname before joining a group")
        if nickname and is_blocked(nickname):
            raise HTTPException(status_code=422, detail="That nickname isn't allowed — please pick a friendlier one.")
        if group_name and is_blocked(group_name):
            raise HTTPException(status_code=422, detail="That group name isn't allowed — please pick a friendlier one.")
        if group_code and nickname:
            dup = conn.execute(
                "SELECT child_id FROM leaderboard_identity WHERE group_code = ? "
                "AND nickname = ? COLLATE NOCASE AND child_id != ?",
                (group_code, nickname, child_id),
            ).fetchone()
            if dup:
                raise HTTPException(status_code=409, detail="That nickname is already taken in this group")
            # The board itself is the other place a nickname gets claimed
            # (the iOS app posts scores without ever setting an identity):
            # a name held there by a different family is taken too.
            has_scores = conn.execute(
                "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'scores'"
            ).fetchone()
            if has_scores:
                claim = conn.execute(
                    "SELECT parent_id FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
                    (group_code, nickname),
                ).fetchone()
                if claim and claim["parent_id"] != parent["id"]:
                    raise HTTPException(status_code=409, detail="That nickname is already taken in this group")
        # One player, one row per group (Som, 2026-11-12): a rename
        # inside the SAME group must MOVE the child's board row to the
        # new nickname, not leave the old row behind and start a second
        # one. If a row already exists under the new name and it is also
        # this family's (or unowned), the two merge by MAX, exactly as
        # score posts merge. Rows owned by another family are never
        # touched (the claim check above has already refused those).
        if (
            row and group_code and nickname
            and row["group_code"] == group_code
            and row["nickname"] and row["nickname"].lower() != nickname.lower()
        ):
            has_scores = conn.execute(
                "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'scores'"
            ).fetchone()
            if has_scores:
                old_row = conn.execute(
                    "SELECT nickname, parent_id FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
                    (group_code, row["nickname"]),
                ).fetchone()
                if old_row and (old_row["parent_id"] is None or old_row["parent_id"] == parent["id"]):
                    new_row = conn.execute(
                        "SELECT nickname, parent_id FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
                        (group_code, nickname),
                    ).fetchone()
                    if new_row and new_row["nickname"] != old_row["nickname"]:
                        if new_row["parent_id"] is None or new_row["parent_id"] == parent["id"]:
                            conn.execute(
                                """UPDATE scores SET
                                     xp = MAX(xp, (SELECT xp FROM scores WHERE group_code = ? AND nickname = ?)),
                                     quiz_streak_best = MAX(quiz_streak_best, (SELECT quiz_streak_best FROM scores WHERE group_code = ? AND nickname = ?)),
                                     quiz_correct_total = MAX(quiz_correct_total, (SELECT quiz_correct_total FROM scores WHERE group_code = ? AND nickname = ?)),
                                     missions_done = MAX(missions_done, (SELECT missions_done FROM scores WHERE group_code = ? AND nickname = ?)),
                                     parent_id = COALESCE(parent_id, ?)
                                   WHERE group_code = ? AND nickname = ?""",
                                (group_code, old_row["nickname"],
                                 group_code, old_row["nickname"],
                                 group_code, old_row["nickname"],
                                 group_code, old_row["nickname"],
                                 old_row["parent_id"],
                                 group_code, new_row["nickname"]),
                            )
                            conn.execute(
                                "DELETE FROM scores WHERE group_code = ? AND nickname = ?",
                                (group_code, old_row["nickname"]),
                            )
                    elif not new_row:
                        conn.execute(
                            "UPDATE scores SET nickname = ? WHERE group_code = ? AND nickname = ?",
                            (nickname, group_code, old_row["nickname"]),
                        )
        conn.execute(
            """INSERT INTO leaderboard_identity (child_id, group_code, nickname, group_name, updated_at)
               VALUES (?, ?, ?, ?, ?)
               ON CONFLICT(child_id) DO UPDATE SET
                 group_code = excluded.group_code, nickname = excluded.nickname,
                 group_name = excluded.group_name, updated_at = excluded.updated_at""",
            (child_id, group_code, nickname, group_name, time.time()),
        )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


@router.delete("/children/{child_id}/leaderboard-identity")
def delete_leaderboard_identity(child_id: str, request: Request):
    """Clear the child's leaderboard identity (Leave group). The score
    itself stays on the board unless deleted separately — this only
    stops a new device rejoining the old group."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        conn.execute("DELETE FROM leaderboard_identity WHERE child_id = ?", (child_id,))
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


class MyNameIn(BaseModel):
    english: str = Field("", max_length=60)
    devanagari: str = Field("", max_length=60)


@router.get("/children/{child_id}/myname")
def get_myname(child_id: str, request: Request):
    """The child's name in English + Devanagari (Trace: My Name)."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        row = conn.execute(
            "SELECT english, devanagari FROM myname WHERE child_id = ?", (child_id,)
        ).fetchone()
        if not row:
            return {"english": "", "devanagari": ""}
        return {"english": row["english"], "devanagari": row["devanagari"]}
    finally:
        conn.close()


@router.post("/children/{child_id}/myname")
def save_myname(child_id: str, body: MyNameIn, request: Request):
    """Save the child's name in English + Devanagari."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        row = conn.execute(
            "SELECT english, devanagari FROM myname WHERE child_id = ?", (child_id,)
        ).fetchone()
        english = body.english if body.english else (row["english"] if row else "")
        devanagari = body.devanagari if body.devanagari else (row["devanagari"] if row else "")
        conn.execute(
            """INSERT INTO myname (child_id, english, devanagari, updated_at)
               VALUES (?, ?, ?, ?)
               ON CONFLICT(child_id) DO UPDATE SET
                 english = excluded.english, devanagari = excluded.devanagari,
                 updated_at = excluded.updated_at""",
            (child_id, english, devanagari, time.time()),
        )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


@router.get("/admin/tables")
def admin_tables(request: Request):
    """Read-only database browser for the signed-in parent: every data
    table that holds this family's synced progress, with its columns and
    rows (capped at 500 per table). Scoped to the parent's own children
    only. The auth tables (parents, magic_links, sessions — token hashes)
    are never exposed here. GET only: this can never change data."""
    # Data tables only — never the auth/token tables.
    TABLES = [
        "children", "progress", "missions", "shop", "mystery",
        "streaks", "map_found", "map_state", "deck_rewards",
        "writing", "trace_xp", "writing_boxes", "writing_state",
        "suga_taught", "suga_state", "myghar",
        "game_daily", "game_best", "quiz_stats", "quiz_daily", "quiz_missed",
        "leaderboard_identity", "myname", "spend_keys",
    ]
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        kids = conn.execute(
            "SELECT id FROM children WHERE parent_id = ?", (parent["id"],)
        ).fetchall()
        child_ids = [k["id"] for k in kids]
        out = []
        for table in TABLES:
            cols = [r["name"] for r in conn.execute(
                f'PRAGMA table_info("{table}")').fetchall()]
            if not cols:
                continue
            if table == "children":
                rows = conn.execute(
                    f'SELECT * FROM "{table}" WHERE parent_id = ? LIMIT 500',
                    (parent["id"],)).fetchall()
            else:
                if not child_ids:
                    rows = []
                else:
                    ph = ",".join("?" for _ in child_ids)
                    rows = conn.execute(
                        f'SELECT * FROM "{table}" WHERE child_id IN ({ph}) LIMIT 500',
                        child_ids).fetchall()
            out.append({
                "name": table,
                "columns": cols,
                "count": len(rows),
                "rows": [[r[c] for c in cols] for r in rows],
            })
        return {"tables": out}
    finally:
        conn.close()


@router.post("/children/{child_id}/certificate")
def award_certificate(child_id: str, request: Request):
    """Record the certificate award date for a child (first time only).
    The web page calls this when it finds the child has finished all 22
    decks; the date is then stable across devices. Returns the award date
    as an ISO date string."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        child = _child_of_parent(conn, parent["id"], child_id)
        if child["cert_earned_at"]:
            awarded = child["cert_earned_at"]
        else:
            awarded = time.time()
            conn.execute(
                "UPDATE children SET cert_earned_at = ? WHERE id = ?",
                (awarded, child_id),
            )
            conn.commit()
        return {
            "child_id": child["id"],
            "name": child["name"],
            "cert_earned_at": awarded,
            "cert_date": time.strftime("%B %d, %Y", time.localtime(awarded)),
        }
    finally:
        conn.close()


@router.delete("/children/{child_id}")
def delete_child(child_id: str, request: Request):
    """Delete a child and all their progress (COPPA: deletion on request)."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        identity = conn.execute(
            "SELECT group_code, nickname FROM leaderboard_identity WHERE child_id = ?",
            (child_id,),
        ).fetchone()
        conn.execute("DELETE FROM progress WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM missions WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM shop WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM mystery WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM streaks WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM reminder_log WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM map_found WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM map_state WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM deck_rewards WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM writing WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM trace_xp WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM writing_boxes WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM writing_state WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM suga_taught WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM suga_state WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM myghar WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM game_daily WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM game_best WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM quiz_stats WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM quiz_daily WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM quiz_missed WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM leaderboard_identity WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM myname WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM spend_keys WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM ask_log WHERE child_id = ?", (child_id,))
        # Friend games (games.py owns the tables; they exist whenever
        # the games router has been imported, which main.py does at
        # startup). A deleted child's games vanish; games against a
        # surviving opponent are removed too — the opponent's list
        # simply no longer shows them.
        if conn.execute("SELECT name FROM sqlite_master WHERE type='table'"
                        " AND name='friend_games'").fetchone():
            conn.execute("DELETE FROM friend_games WHERE challenger = ? OR opponent = ?",
                         (child_id, child_id))
            conn.execute("DELETE FROM game_rewards WHERE child_id = ?", (child_id,))
        # Leaderboard presence goes too (audit M4): a deleted child's
        # nickname and stats must not linger on the public board. The
        # row is theirs when this parent posted it, or when it is
        # unowned and matches their board identity exactly.
        if identity and conn.execute("SELECT name FROM sqlite_master WHERE type='table'"
                                     " AND name='scores'").fetchone():
            conn.execute(
                "DELETE FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE"
                " AND (parent_id = ? OR parent_id IS NULL)",
                (identity["group_code"], identity["nickname"], parent["id"]),
            )
        conn.execute("DELETE FROM xp_daily WHERE child_id = ?", (child_id,))
        conn.execute("DELETE FROM children WHERE id = ?", (child_id,))
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


@router.delete("/me")
def delete_account(request: Request):
    """Delete the whole parent account: children, progress, sessions, links."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        child_ids = [r["id"] for r in conn.execute(
            "SELECT id FROM children WHERE parent_id = ?", (parent["id"],)).fetchall()]
        identities = []
        if child_ids:
            _ph0 = ",".join("?" for _ in child_ids)
            identities = conn.execute(
                f"SELECT group_code, nickname FROM leaderboard_identity WHERE child_id IN ({_ph0})",
                child_ids,
            ).fetchall()
        if child_ids:
            ph = ",".join("?" for _ in child_ids)
            conn.execute(f"DELETE FROM progress WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM missions WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM shop WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM mystery WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM streaks WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM map_found WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM map_state WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM deck_rewards WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM writing WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM trace_xp WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM writing_boxes WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM writing_state WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM suga_taught WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM suga_state WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM myghar WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM game_daily WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM game_best WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM quiz_stats WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM quiz_daily WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM quiz_missed WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM leaderboard_identity WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM myname WHERE child_id IN ({ph})", child_ids)
            if conn.execute("SELECT name FROM sqlite_master WHERE type='table'"
                            " AND name='friend_games'").fetchone():
                conn.execute(f"DELETE FROM friend_games WHERE challenger IN ({ph}) OR opponent IN ({ph})",
                             child_ids + child_ids)
                conn.execute(f"DELETE FROM game_rewards WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM spend_keys WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM ask_log WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM xp_daily WHERE child_id IN ({ph})", child_ids)
            conn.execute(f"DELETE FROM reminder_log WHERE child_id IN ({ph})", child_ids)
            # Public board rows for this family's children go too
            # (audit M4) - same ownership rule as delete_child.
            if conn.execute("SELECT name FROM sqlite_master WHERE type='table'"
                            " AND name='scores'").fetchone():
                for ident in identities:
                    conn.execute(
                        "DELETE FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE"
                        " AND (parent_id = ? OR parent_id IS NULL)",
                        (ident["group_code"], ident["nickname"], parent["id"]),
                    )
        # Groups the account owned stay for their other members, but
        # become ownerless rather than pointing at a deleted parent.
        if conn.execute("SELECT name FROM sqlite_master WHERE type='table'"
                        " AND name='groups'").fetchone():
            conn.execute("UPDATE groups SET owner_parent_id = NULL WHERE owner_parent_id = ?",
                         (parent["id"],))
        conn.execute("DELETE FROM children WHERE parent_id = ?", (parent["id"],))
        conn.execute("DELETE FROM sessions WHERE parent_id = ?", (parent["id"],))
        # Streak reminders stop too: the parent's device tokens go, so
        # no phone keeps getting reminders for a deleted account. The
        # game-notification opt-in (parent_prefs) goes with them —
        # otherwise an orphan row would linger for a deleted parent.
        conn.execute("DELETE FROM device_tokens WHERE parent_id = ?", (parent["id"],))
        conn.execute("DELETE FROM parent_prefs WHERE parent_id = ?", (parent["id"],))
        conn.execute("DELETE FROM magic_links WHERE parent_id = ?", (parent["id"],))
        conn.execute("DELETE FROM signin_codes WHERE email = ?", (parent["email"],))
        conn.execute("DELETE FROM signin_log WHERE parent_id = ?", (parent["id"],))
        if conn.execute("SELECT name FROM sqlite_master WHERE type='table'"
                        " AND name='digest_log'").fetchone():
            conn.execute("DELETE FROM digest_log WHERE parent_id = ?", (parent["id"],))
        conn.execute("DELETE FROM parents WHERE id = ?", (parent["id"],))
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()
