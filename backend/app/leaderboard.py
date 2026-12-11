"""
Ghar family leaderboard — invite-code groups, parent-account auth.

Three endpoints:
  POST /leaderboard/group          -> {"code": "TIGER-42"}
  POST /leaderboard/score          -> submit/update a player's stats
  POST /leaderboard/reactions      -> send a reaction sticker to a board-mate
  DELETE /leaderboard/{code}/score -> delete one player's row (nickname query param)
  GET  /leaderboard/{code}         -> ranked player list for the group

Design notes for Som:
- The group code is the INVITE, not the auth. Since 2026-11-09, a score
  row posted WITH a parent session token (the website always sends the
  30-day Bearer token) is tied to that parent: another parent gets a 409
  instead of overwriting it, and only the posting parent can delete it.
  The iOS app posts WITHOUT a token (it has no accounts) and keeps
  working — but an untokened post can never overwrite or delete a
  token-backed row. Reading the board (GET) stays open so a shared code
  still lets grandparents view it.
- One SQLite table. The app POSTs its local stats (XP, quiz streak best,
  quiz correct total, missions done) after playing; the app sorts into the
  four boards client-side, so the server just stores and returns raw stats.
  Scores merge by MAX so a stale post never lowers a score.
- Fly.io note: the DB file lives on disk. Fly's filesystem is ephemeral —
  attach a volume (fly volumes create) and set the DB path to it, or scores
  reset on every deploy. Fine to skip for the first test, required after.
"""
import os
import secrets
from datetime import date, timedelta
import sqlite3
import time
from pathlib import Path

from fastapi import APIRouter, HTTPException, Request
from pydantic import BaseModel, Field

from .accounts import (
    _db as _accounts_db, _hash_token, _slide_session, _client_ip,
    _parent_from_session, _child_of_parent, _today_eastern,
)
from .profanity import is_blocked

router = APIRouter(prefix="/leaderboard", tags=["leaderboard"])

# Overridable via env for Fly volumes, e.g. DB_PATH=/data/leaderboard.db
DB_PATH = Path(os.environ.get("DB_PATH", Path(__file__).parent / "data" / "leaderboard.db"))

_CODE_WORDS = [
    "TIGER", "PANDA", "YETI", "EAGLE", "COBRA", "MONKEY", "RHINO", "LEOPARD",
    "FALCON", "BEAR", "WOLF", "OTTER", "PARROT", "TURTLE", "FOX", "DEER",
]


def _active_day_streak(count, last_day) -> int:
    """Current streak only: the stored count while the last active
    day is today or yesterday (Eastern), otherwise 0."""
    if count is None:
        return 0
    today = _today_eastern()
    yesterday = (date.fromisoformat(today) - timedelta(days=1)).isoformat()
    return int(count) if last_day in (today, yesterday) else 0


def _optional_parent(conn: sqlite3.Connection, request: Request):
    """Resolve the Bearer session token to a parent row, or None when no
    token is sent. The iOS app posts scores without a parent session
    (it has no accounts), so writes without a token are still accepted
    — but they may never touch a score posted WITH a token (see below).
    Raises 401 only when a token IS sent but is invalid/expired."""
    auth = request.headers.get("authorization", "")
    if not auth:
        return None
    if not auth.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="Invalid session token")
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


def _db() -> sqlite3.Connection:
    # Reuse the accounts connection so the parents/sessions tables (needed
    # by _parent_from_session) are guaranteed to exist on this same file.
    conn = _accounts_db()
    conn.execute(
        """CREATE TABLE IF NOT EXISTS groups (
               code TEXT PRIMARY KEY,
               created_at REAL NOT NULL)"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS group_create_log (
               ip TEXT NOT NULL, created_at REAL NOT NULL)"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS score_post_log (
               ip TEXT NOT NULL, created_at REAL NOT NULL)"""
    )
    # Blocks (added 2026-12-02, Ghar 1.1 Phase 2, UGC safeguards): a
    # signed-in parent hides a nickname from their own board view.
    # Scoped by group — a nickname only exists inside one group.
    # The app UI and the report queue are Phase 4; this is the table
    # plus the read-side filter plus the block/unblock endpoints.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS blocks (
               blocker_parent_id TEXT NOT NULL,
               group_code TEXT NOT NULL,
               blocked_nickname TEXT NOT NULL,
               created_at REAL NOT NULL,
               PRIMARY KEY (blocker_parent_id, group_code, blocked_nickname))"""
    )
    # Co-leaders / admins (added 2026-12-05, kick feature). The group
    # creator can promote members to co-leader; co-leaders can kick
    # regular members. Only the owner can promote/demote. The owner
    # lives on groups.owner_parent_id, NOT here.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS group_admins (
               group_code TEXT NOT NULL,
               parent_id TEXT NOT NULL,
               created_at REAL NOT NULL,
               PRIMARY KEY (group_code, parent_id))"""
    )
    # Kicked members (added 2026-12-05, kick feature). A kick deletes
    # the member's scores and records them here so they can't rejoin:
    # score posts are rejected when the caller's parent_id OR nickname
    # matches a kick for that group. Both are stored because an iOS
    # post can be anonymous (no parent_id) — the nickname still blocks
    # a same-name rejoin, and the parent_id blocks a rename rejoin.
    # kicked_nickname is stored uppercased; compare uppercased.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS group_kicks (
               group_code TEXT NOT NULL,
               kicked_parent_id TEXT,
               kicked_nickname TEXT NOT NULL,
               kicked_by_parent_id TEXT NOT NULL,
               created_at REAL NOT NULL,
               PRIMARY KEY (group_code, kicked_nickname))"""
    )
    # Migration: group display name (added 2026-10-19).
    cols = [r["name"] for r in conn.execute("PRAGMA table_info(groups)").fetchall()]
    if "name" not in cols:
        conn.execute("ALTER TABLE groups ADD COLUMN name TEXT")
    # Migration: group owner (added 2026-11-09, security fix). The parent
    # account that created the group.
    cols = [r["name"] for r in conn.execute("PRAGMA table_info(groups)").fetchall()]
    if "owner_parent_id" not in cols:
        conn.execute("ALTER TABLE groups ADD COLUMN owner_parent_id TEXT")
    # Migration: owner child (added 2026-12-06, crown fix). The specific
    # learner who created the group. A parent can have several children
    # in one group, so owner_parent_id alone can't say which one is the
    # creator — resolving the crown from the first scores row with that
    # parent_id put it on a sibling (baht) instead of the creator.
    # NULL for groups created before this (Bhatmas etc.) — those fall
    # back to the parent_id lookup.
    cols = [r["name"] for r in conn.execute("PRAGMA table_info(groups)").fetchall()]
    if "owner_child_id" not in cols:
        conn.execute("ALTER TABLE groups ADD COLUMN owner_child_id TEXT")
    conn.execute(
        """CREATE TABLE IF NOT EXISTS scores (
               group_code TEXT NOT NULL,
               nickname TEXT NOT NULL,
               xp INTEGER NOT NULL DEFAULT 0,
               quiz_streak_best INTEGER NOT NULL DEFAULT 0,
               quiz_correct_total INTEGER NOT NULL DEFAULT 0,
               missions_done INTEGER NOT NULL DEFAULT 0,
               day_streak INTEGER NOT NULL DEFAULT 0,
               updated_at REAL NOT NULL,
               PRIMARY KEY (group_code, nickname),
               FOREIGN KEY (group_code) REFERENCES groups(code))"""
    )
    # Migration: score owner (added 2026-11-09, security fix). The parent
    # account that posted this score; only that parent may update or
    # delete it. Older rows have NULL and are treated as unowned.
    cols = [r["name"] for r in conn.execute("PRAGMA table_info(scores)").fetchall()]
    if "parent_id" not in cols:
        conn.execute("ALTER TABLE scores ADD COLUMN parent_id TEXT")
    # Migration: daily streak (added 2026-12-02). The player's current
    # consecutive-days streak, so the board can rank by it. Older rows
    # default to 0 and pick it up on the next score post.
    if "day_streak" not in cols:
        conn.execute("ALTER TABLE scores ADD COLUMN day_streak INTEGER NOT NULL DEFAULT 0")
    # Reaction stickers (website, 2026-11-13): one row per sticker sent.
    # The day column is the Eastern calendar day, for the daily cap.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS reactions (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               group_code TEXT NOT NULL,
               from_child TEXT NOT NULL,
               from_nickname TEXT NOT NULL,
               to_nickname TEXT NOT NULL,
               sticker TEXT NOT NULL,
               day TEXT NOT NULL,
               created_at REAL NOT NULL)"""
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_reactions_board"
        " ON reactions (group_code, to_nickname, created_at)")
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_reactions_sender_day"
        " ON reactions (from_child, day)")
    # Weekly leagues (website, 2026-11-13): one row per board player —
    # their current league tier and the XP baseline their week began at.
    conn.execute(
        """CREATE TABLE IF NOT EXISTS league_state (
               group_code TEXT NOT NULL,
               nickname TEXT NOT NULL,
               tier INTEGER NOT NULL DEFAULT 0,
               week_start TEXT NOT NULL,
               xp_baseline INTEGER NOT NULL DEFAULT 0,
               PRIMARY KEY (group_code, nickname))"""
    )
    # Weekly-earnings tally (2026-11-14): week_earned accumulates the
    # XP a signed-in player actually EARNED this week (from the
    # lifetime-earned deltas in their score posts); last_earned is the
    # last lifetime figure seen (-1 = never). Guarded ALTERs so an
    # existing production table gains the columns in place.
    _league_cols = {r[1] for r in conn.execute("PRAGMA table_info(league_state)")}
    if "week_earned" not in _league_cols:
        conn.execute("ALTER TABLE league_state ADD COLUMN week_earned INTEGER NOT NULL DEFAULT 0")
    if "last_earned" not in _league_cols:
        conn.execute("ALTER TABLE league_state ADD COLUMN last_earned INTEGER NOT NULL DEFAULT -1")
    conn.commit()
    return conn


def _sanitize_name(name: str) -> str:
    """Turn a user-typed group name into a code-safe prefix: uppercase
    alphanumeric, max 12 chars. Returns '' if nothing usable remains."""
    clean = "".join(c for c in name.upper() if c.isalnum())
    return clean[:12]


def _new_code(conn: sqlite3.Connection, name: str = "") -> str:
    prefix = _sanitize_name(name) if name else ""
    for _ in range(20):
        base = prefix if prefix else secrets.choice(_CODE_WORDS)
        # 4-digit suffix (audit hardening, 2026-11-12): the old 2-digit
        # suffix made ~1,440 word codes — few enough to enumerate and
        # read strangers' boards. 4 digits make 160,000, drawn with
        # secrets (the old code used the predictable random module).
        # The prefix is capped at 11 so a code never exceeds the
        # 16-char limit the clients already enforce. Existing codes
        # keep working — only new groups get the longer suffix.
        code = f"{base[:11]}-{secrets.randbelow(10000):04d}"
        exists = conn.execute("SELECT 1 FROM groups WHERE code = ?", (code,)).fetchone()
        if not exists:
            return code
    raise HTTPException(status_code=500, detail="Could not generate a unique group code")


class ScoreIn(BaseModel):
    group_code: str = Field(..., min_length=3, max_length=16)
    nickname: str = Field(..., min_length=1, max_length=20)
    # Upper bounds (hardening, 2026-11-12): merges take the MAX, so one
    # tampered post of xp=2 billion would top the board forever. The caps
    # sit far above anything a real player can reach.
    xp: int = Field(0, ge=0, le=1000000)
    # Lifetime XP earned (never spent down), sent by the website since
    # 2026-11-14 so the weekly league can count earnings even when the
    # spendable balance above is below its old peak. Optional: the app
    # and older clients simply do not send it.
    xp_earned: int | None = Field(default=None, ge=0, le=1000000)
    quiz_streak_best: int = Field(0, ge=0, le=100000)
    quiz_correct_total: int = Field(0, ge=0, le=1000000)
    missions_done: int = Field(0, ge=0, le=100000)
    # Current consecutive-days streak (daily streak), so the board can
    # rank by it. The app posts the synced streak count.
    day_streak: int = Field(0, ge=0, le=100000)


_LAST_CLEANUP = 0.0


def _cleanup_stale_groups(conn: sqlite3.Connection, days: int = 365):
    """Delete groups (and their scores) with no activity in `days`.
    Activity = latest score submission, or group creation if no scores yet.
    Runs lazily on write endpoints — no scheduler needed. Throttled
    (audit M5): the scan joins every group against every score, so it
    now runs at most once an hour per process instead of inside every
    single score post and group creation."""
    global _LAST_CLEANUP
    now = time.time()
    if now - _LAST_CLEANUP < 3600:
        return
    _LAST_CLEANUP = now
    cutoff = time.time() - days * 86400
    rows = conn.execute(
        """SELECT g.code FROM groups g
           LEFT JOIN scores s ON s.group_code = g.code
           GROUP BY g.code
           HAVING MAX(COALESCE(s.updated_at, g.created_at)) < ?""",
        (cutoff,),
    ).fetchall()
    stale = [r["code"] for r in rows]
    if stale:
        placeholders = ",".join("?" for _ in stale)
        conn.execute(f"DELETE FROM scores WHERE group_code IN ({placeholders})", stale)
        conn.execute(f"DELETE FROM groups WHERE code IN ({placeholders})", stale)


class GroupIn(BaseModel):
    name: str = Field("", max_length=30)
    # The learner creating the group (crown fix, 2026-12-06): the app
    # sends the active child_id so the server records which child is
    # the creator. Optional — the website and old app versions don't
    # send it, and the crown then falls back to the parent_id lookup.
    child_id: str = Field("", max_length=64)


def _group_owner(conn: sqlite3.Connection, code: str):
    """The group's owner parent_id, or None (group not found or ownerless)."""
    row = conn.execute("SELECT owner_parent_id FROM groups WHERE code = ?", (code,)).fetchone()
    return row["owner_parent_id"] if row else None


def _owner_nickname(conn: sqlite3.Connection, code: str):
    """The group leader's nickname (for the crown badge), or None.
    Prefers the recorded creator child (owner_child_id, crown fix
    2026-12-06): a parent can have several children in one group, so
    resolving from the first scores row with the parent_id can land the
    crown on a sibling who posted first. When a creator child is
    recorded but its identity hasn't landed yet (the app saves it right
    after creating the group), return None rather than falling back —
    no crown beats a crown on the wrong child; it appears on the next
    refresh once the identity is saved. Falls back to the first-row
    lookup only for groups with no recorded creator child (created
    before this, or via the website)."""
    owner_id = _group_owner(conn, code)
    if not owner_id:
        return None
    owner_child_id = None
    try:
        grow = conn.execute(
            "SELECT owner_child_id FROM groups WHERE code = ?", (code,)
        ).fetchone()
        owner_child_id = grow["owner_child_id"] if grow else None
    except Exception:
        owner_child_id = None
    if owner_child_id:
        irow = conn.execute(
            "SELECT nickname FROM leaderboard_identity WHERE child_id = ? AND group_code = ?",
            (owner_child_id, code),
        ).fetchone()
        if irow:
            return irow["nickname"]
        # Creator child recorded but identity not saved yet — no crown
        # (not a sibling's). It appears once the identity lands.
        return None
    orow = conn.execute(
        "SELECT nickname FROM scores WHERE group_code = ? AND parent_id = ?",
        (code, owner_id),
    ).fetchone()
    return orow["nickname"] if orow else None


def _is_group_admin(conn: sqlite3.Connection, code: str, parent_id: str) -> bool:
    """True when parent_id is a co-leader of this group."""
    if not parent_id:
        return False
    row = conn.execute(
        "SELECT 1 FROM group_admins WHERE group_code = ? AND parent_id = ?",
        (code, parent_id),
    ).fetchone()
    return row is not None


def _is_group_leader(conn: sqlite3.Connection, code: str, parent_id: str) -> bool:
    """True when parent_id is the group owner OR a co-leader. Only leaders
    may kick; only the owner may promote/demote (see the endpoints)."""
    if not parent_id:
        return False
    if _group_owner(conn, code) == parent_id:
        return True
    return _is_group_admin(conn, code, parent_id)


def _member_parent_id(conn: sqlite3.Connection, code: str, nickname: str):
    """The parent_id behind a member's scores row, or None when the row
    is anonymous / missing. Nicknames match case-insensitively."""
    row = conn.execute(
        "SELECT parent_id FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
        (code, nickname.strip()),
    ).fetchone()
    return row["parent_id"] if row else None


def _is_kicked(conn: sqlite3.Connection, code: str, parent_id, nickname: str) -> bool:
    """True when this parent_id OR nickname is kicked from the group.
    Nickname compares uppercased (kicks store it that way)."""
    if parent_id:
        row = conn.execute(
            "SELECT 1 FROM group_kicks WHERE group_code = ? AND kicked_parent_id = ?",
            (code, parent_id),
        ).fetchone()
        if row:
            return True
    row = conn.execute(
        "SELECT 1 FROM group_kicks WHERE group_code = ? AND kicked_nickname = ?",
        (code, nickname.strip().upper()),
    ).fetchone()
    return row is not None


@router.post("/group")
def create_group(g: GroupIn, request: Request):
    """Create a leaderboard group. Optional name becomes the code prefix:
    \"Pyakurel\" -> \"PYAKUREL-42\". A parent session token is recorded
    as the owner when present; the iOS app creates groups without one.
    Returns {"code": ..., "name": ...}."""
    conn = _db()
    try:
        parent = _optional_parent(conn, request)
        if g.name and is_blocked(g.name):
            raise HTTPException(status_code=422, detail="That group name isn't allowed — please pick a friendlier one.")
        # Caps (Som, 2026-11-12): a signed-in account may own at most 20
        # groups, and group creation overall is rate-limited to 20 per
        # hour per IP — the endpoint previously had no limit at all,
        # and the iOS path creates groups without any account.
        if parent:
            n_groups = conn.execute(
                "SELECT COUNT(*) AS n FROM groups WHERE owner_parent_id = ?", (parent["id"],)
            ).fetchone()["n"]
            if n_groups >= 20:
                raise HTTPException(status_code=422, detail="Group limit reached — one account can own up to 20 groups.")
        ip = _client_ip(request)
        hour_ago = time.time() - 3600
        recent = conn.execute(
            "SELECT COUNT(*) AS n FROM group_create_log WHERE ip = ? AND created_at > ?",
            (ip, hour_ago),
        ).fetchone()["n"]
        if recent >= 20:
            raise HTTPException(status_code=429, detail="Too many groups created from here — please wait a while and try again.")
        conn.execute("INSERT INTO group_create_log (ip, created_at) VALUES (?, ?)", (ip, time.time()))
        conn.commit()
        code = _new_code(conn, g.name)
        display = g.name.strip()[:30] if g.name.strip() else None
        # Record which learner created the group (crown fix, 2026-12-06):
        # the owner is a parent, but a parent can have several children
        # in one group, and the crown must sit on the creator, not on
        # whichever sibling posted a score first. Only store it when the
        # child actually belongs to the creating parent; a bad id just
        # means no creator child is recorded (crown falls back).
        owner_child_id = None
        if parent and g.child_id:
            try:
                _child_of_parent(conn, parent["id"], g.child_id)
                owner_child_id = g.child_id
            except Exception:
                owner_child_id = None
        conn.execute(
            "INSERT INTO groups (code, created_at, name, owner_parent_id, owner_child_id) VALUES (?, ?, ?, ?, ?)",
            (code, time.time(), display, parent["id"] if parent else None, owner_child_id),
        )
        conn.commit()
        _cleanup_stale_groups(conn)
        conn.commit()
        return {"code": code, "name": display}
    finally:
        conn.close()


@router.post("/score")
def submit_score(s: ScoreIn, request: Request):
    """Upsert a player's stats. A parent session token, when sent, ties
    the row to that parent: a nickname already held by a different parent
    returns 409, and a row posted WITH a token can never be overwritten
    by a request WITHOUT one. The iOS app posts without a token (it has
    no accounts) and keeps working; scores merge by MAX so a stale post
    never lowers a score."""
    nickname = s.nickname.strip()
    if nickname and is_blocked(nickname):
        raise HTTPException(status_code=422, detail="That nickname isn't allowed.")
    if not nickname:
        raise HTTPException(status_code=422, detail="Nickname can't be blank")
    group_code = s.group_code.strip().upper()
    conn = _db()
    try:
        parent = _optional_parent(conn, request)
        parent_id = parent["id"] if parent else None
        group = conn.execute("SELECT 1 FROM groups WHERE code = ?", (group_code,)).fetchone()
        if not group:
            raise HTTPException(status_code=404, detail="Group code not found")
        # Kicked members can't post (kick feature, 2026-12-05): a kick
        # is recorded by parent_id and by nickname, so a signed-in
        # rejoin under a new name and an anonymous same-name rejoin
        # both bounce.
        if _is_kicked(conn, group_code, parent_id, nickname):
            raise HTTPException(status_code=403, detail="You've been removed from this group")
        # Nicknames are unique per group case-insensitively: "Rej" and
        # "rej" are the same player. Match an existing row ignoring case
        # and keep its spelling, so a case variant merges instead of
        # forking the board into two rows for one name.
        # Rate limit (audit H2, 2026-11-13): score posts were the one
        # write path with no limit at all. Anonymous (iOS) posts get a
        # tighter budget than signed-in ones; both key on the real IP.
        ip = _client_ip(request)
        budget = 120 if parent_id else 30
        recent = conn.execute(
            "SELECT COUNT(*) AS n FROM score_post_log WHERE ip = ? AND created_at > ?",
            (ip, time.time() - 3600),
        ).fetchone()["n"]
        if recent >= budget:
            raise HTTPException(status_code=429, detail="Too many score posts from here — please wait a while and try again.")
        conn.execute("INSERT INTO score_post_log (ip, created_at) VALUES (?, ?)", (ip, time.time()))
        conn.commit()
        existing = conn.execute(
            "SELECT nickname, parent_id, xp, quiz_streak_best, quiz_correct_total, missions_done, day_streak"
            " FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
            (group_code, nickname),
        ).fetchone()
        if existing:
            if existing["parent_id"]:
                # Row is token-backed: only its own parent may update it.
                if parent_id != existing["parent_id"]:
                    raise HTTPException(status_code=409, detail="Nickname already taken in this group")
            nickname = existing["nickname"]
        elif conn.execute(
            "SELECT COUNT(*) AS n FROM scores WHERE group_code = ?", (group_code,)
        ).fetchone()["n"] >= 50:
            # One board holds at most 50 players (audit H2): stops a
            # code-holder burying a real board under fake nicknames.
            raise HTTPException(status_code=422, detail="This group is full — ask a grown-up to make a new one.")
        xp_v, streak_v, total_v, missions_v, day_v = (
            s.xp, s.quiz_streak_best, s.quiz_correct_total, s.missions_done, s.day_streak)
        if parent_id is None:
            # Anonymous posts move an UNOWNED row only in small steps
            # (audit H2). Merges are MAX-only and permanent, so one
            # tokenless post used to be able to pin a row at the
            # 1,000,000 ceiling forever. Honest app play posts after
            # every session and converges within a few posts; a
            # single-shot poisoning is now impossible. Signed-in
            # (account-backed) posts are unaffected.
            base_xp = existing["xp"] if existing else 0
            base_streak = existing["quiz_streak_best"] if existing else 0
            base_total = existing["quiz_correct_total"] if existing else 0
            base_missions = existing["missions_done"] if existing else 0
            base_day = existing["day_streak"] if existing else 0
            xp_v = min(xp_v, base_xp + 250)
            streak_v = min(streak_v, base_streak + 10)
            total_v = min(total_v, base_total + 100)
            missions_v = min(missions_v, base_missions + 25)
            day_v = min(day_v, base_day + 7)
        # Server-authoritative daily streak: for an account-backed
        # player, the board shows the child's CURRENT streak from the
        # streaks table — exactly, not a max. A streak can break and
        # restart lower, and it expires when the last active day is
        # neither today nor yesterday (Eastern); MAX-merging it pinned
        # the board at an old higher number forever. The app syncs
        # progress before posting its score, so this row is current.
        # Players without an identity keep whatever was posted. A
        # lookup failure must never block the score post.
        try:
            ident = conn.execute(
                "SELECT child_id FROM leaderboard_identity WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
                (group_code, nickname),
            ).fetchone()
            if ident:
                srow = conn.execute(
                    "SELECT count, last_day FROM streaks WHERE child_id = ?",
                    (ident["child_id"],),
                ).fetchone()
                if srow is not None:
                    day_v = _active_day_streak(srow["count"], srow["last_day"])
        except Exception:
            pass
        _league_sync(conn, group_code)
        conn.execute(
            """INSERT INTO scores
                 (group_code, nickname, xp, quiz_streak_best, quiz_correct_total, missions_done, day_streak, updated_at, parent_id)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT(group_code, nickname) DO UPDATE SET
                 xp = MAX(scores.xp, excluded.xp),
                 quiz_streak_best = MAX(scores.quiz_streak_best, excluded.quiz_streak_best),
                 quiz_correct_total = MAX(scores.quiz_correct_total, excluded.quiz_correct_total),
                 missions_done = MAX(scores.missions_done, excluded.missions_done),
                 day_streak = excluded.day_streak,
                 updated_at = excluded.updated_at,
                 parent_id = COALESCE(scores.parent_id, excluded.parent_id)""",
            (group_code, nickname, xp_v, streak_v,
             total_v, missions_v, day_v, time.time(), parent_id),
        )
        conn.execute(
            "INSERT OR IGNORE INTO league_state (group_code, nickname, tier, week_start, xp_baseline)"
            " VALUES (?, ?, 0, ?, ?)",
            (group_code, nickname, _week_start_eastern(), existing["xp"] if existing else 0),
        )
        if parent_id is not None and s.xp_earned is not None:
            # Only account-backed posts may feed the earnings tally —
            # an anonymous post could claim any lifetime figure.
            _league_credit_earned(conn, group_code, nickname, s.xp_earned)
        conn.commit()
        _cleanup_stale_groups(conn)
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()



# ------------------------------------------------------------------
# Reaction stickers (website, 2026-11-13 — from the app 1.1 roadmap)
# ------------------------------------------------------------------
# A closed, positive-only set: no free text, nothing negative, nothing
# a profanity filter would ever need to see. A signed-in learner may
# send a few a day to players on their OWN leaderboard board — the
# group is the friends list, exactly like friend games. The iOS app
# already receives them on its board; it learns to send in 1.1.
STICKERS = ["बबाल!", "शाबाश!", "खत्रा!", "👏", "🔥"]
REACTION_DAILY_CAP = 5
REACTION_WINDOW_SECONDS = 7 * 86400


class ReactionIn(BaseModel):
    child_id: str = Field(..., min_length=1, max_length=64)
    to_nickname: str = Field(..., min_length=1, max_length=20)
    sticker: str = Field(..., min_length=1, max_length=16)


@router.post("/reactions")
def send_reaction(r: ReactionIn, request: Request):
    """Send one reaction sticker to a player on the sender's own board.
    Auth is the parent session; the sender is that parent's child, the
    board is the child's own leaderboard group, and the target must
    already have a row on that board (rows the iOS app posted count —
    app players can receive before they can send). At most
    REACTION_DAILY_CAP sends per child per day (Eastern): generous
    enough for friends, too few to be a nuisance."""
    if r.sticker not in STICKERS:
        raise HTTPException(status_code=422, detail="That sticker isn't one of the choices.")
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        child = _child_of_parent(conn, parent["id"], r.child_id)
        ident = conn.execute(
            "SELECT group_code, nickname FROM leaderboard_identity WHERE child_id = ?",
            (child["id"],),
        ).fetchone()
        if not ident or not ident["group_code"] or not ident["nickname"]:
            raise HTTPException(status_code=422, detail="Join a leaderboard group first — stickers travel inside your group.")
        group_code = ident["group_code"].strip().upper()
        from_nickname = ident["nickname"]
        target = conn.execute(
            "SELECT nickname FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
            (group_code, r.to_nickname.strip()),
        ).fetchone()
        if not target:
            raise HTTPException(status_code=404, detail="That player isn't on your board.")
        to_nickname = target["nickname"]
        if to_nickname.lower() == from_nickname.lower():
            raise HTTPException(status_code=422, detail="That one's yours — send stickers to your friends!")
        day = _today_eastern()
        used = conn.execute(
            "SELECT COUNT(*) AS n FROM reactions WHERE from_child = ? AND day = ?",
            (child["id"], day),
        ).fetchone()["n"]
        if used >= REACTION_DAILY_CAP:
            raise HTTPException(status_code=429, detail="You've sent all today's stickers — more tomorrow!")
        conn.execute(
            "INSERT INTO reactions (group_code, from_child, from_nickname, to_nickname, sticker, day, created_at)"
            " VALUES (?, ?, ?, ?, ?, ?, ?)",
            (group_code, child["id"], from_nickname, to_nickname, r.sticker, day, time.time()),
        )
        conn.commit()
        return {"ok": True, "remaining": REACTION_DAILY_CAP - used - 1}
    finally:
        conn.close()



# ------------------------------------------------------------------
# Weekly leagues (website, 2026-11-13 — from the app 1.1 roadmap)
# ------------------------------------------------------------------
# Kansa (bronze) -> Chandi (silver) -> Sun (gold) -> Hira (diamond).
# Everyone starts in Kansa. A league week runs Monday-to-Monday
# (Eastern). A player's weekly XP is the BETTER of two measures:
# (1) the earnings tally — XP actually earned this week, accumulated
# from the lifetime-earned figures in signed-in score posts, so shop
# spending can never mask a week's play (Som's report, 2026-11-14:
# his balance sat below its old peak and the week read zero); and
# (2) board XP minus the baseline snapshotted when the week began —
# the only signal players without an earned figure (the iOS app)
# produce. The first look after a boundary settles the finished
# week — see _league_sync.
LEAGUES = ["Kansa", "Chandi", "Sun", "Hira"]


def _week_start_eastern() -> str:
    """Monday (YYYY-MM-DD) of the current Eastern week."""
    today = date.fromisoformat(_today_eastern())
    return (today - timedelta(days=today.weekday())).isoformat()


# Per-post ceiling for the earnings tally: no single post can add
# more than a full day's XP cap to a week, so a tampered client
# cannot pin a league tally at the 1,000,000 field ceiling in one go.
_LEAGUE_CREDIT_PER_POST = 2000


def _league_credit_earned(conn, group_code, nickname, earned):
    """Fold one signed-in post's lifetime-earned figure into the
    poster's weekly tally. The first figure ever seen only sets
    last_earned (that XP was not necessarily earned this week, in
    this group); later figures add their positive delta. A lower
    figure (a behind device catching up) changes nothing."""
    row = conn.execute(
        "SELECT nickname, week_earned, last_earned FROM league_state"
        " WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
        (group_code, nickname),
    ).fetchone()
    if row is None:
        return
    nick = row["nickname"]
    if row["last_earned"] < 0:
        conn.execute(
            "UPDATE league_state SET last_earned = ? WHERE group_code = ? AND nickname = ?",
            (earned, group_code, nick))
    elif earned > row["last_earned"]:
        delta = min(earned - row["last_earned"], _LEAGUE_CREDIT_PER_POST)
        conn.execute(
            "UPDATE league_state SET week_earned = week_earned + ?, last_earned = ?"
            " WHERE group_code = ? AND nickname = ?",
            (delta, earned, group_code, nick))


def _league_sync(conn, group_code):
    """Bring the group's league state up to date; return
    {nickname: (tier_index, week_xp)} for every player on the board.

    Settlement rules (family-sized boards, deliberately gentle):
    - Only players who gained XP in the finished week are ranked
      (gain = the hybrid weekly figure described above).
    - With at least two ranked, the top finisher(s) climb one league
      (Hira is the ceiling).
    - With at least three ranked, the bottom finisher(s) also drop
      one (Kansa is the floor) — nobody drops for losing a two-player
      week, and a week with no gains changes nothing.
    - Exactly one settlement per return, however long the group was
      away: baselines simply re-snapshot at the boundary look.
    Score posts call this BEFORE their upsert, so at settlement time
    every player's xp is still the finished week's final number."""
    monday = _week_start_eastern()
    rows = conn.execute(
        "SELECT nickname, xp FROM scores WHERE group_code = ?", (group_code,)
    ).fetchall()
    on_board = {r["nickname"] for r in rows}
    state = {
        r["nickname"]: dict(r)
        for r in conn.execute(
            "SELECT nickname, tier, week_start, xp_baseline, week_earned, last_earned"
            " FROM league_state WHERE group_code = ?",
            (group_code,),
        ).fetchall()
    }
    # Prune players who left the board (score deleted or renamed —
    # a rename restarts the player in Kansa under the new name).
    for nick in list(state):
        if nick not in on_board:
            conn.execute(
                "DELETE FROM league_state WHERE group_code = ? AND nickname = ?",
                (group_code, nick))
            del state[nick]
    if any(st["week_start"] < monday for st in state.values()):
        gains = {
            r["nickname"]: max(state[r["nickname"]]["week_earned"],
                               max(0, r["xp"] - state[r["nickname"]]["xp_baseline"]))
            for r in rows if r["nickname"] in state
        }
        ranked = {n: g for n, g in gains.items() if g > 0}
        if len(ranked) >= 2:
            top = max(ranked.values())
            bottom = min(ranked.values())
            for n, g in ranked.items():
                if g == top:
                    state[n]["tier"] = min(len(LEAGUES) - 1, state[n]["tier"] + 1)
                elif g == bottom and len(ranked) >= 3:
                    state[n]["tier"] = max(0, state[n]["tier"] - 1)
        for r in rows:
            st = state.get(r["nickname"])
            if st and st["week_start"] < monday:
                st["week_start"] = monday
                st["xp_baseline"] = r["xp"]
                st["week_earned"] = 0
    out = {}
    for r in rows:
        st = state.get(r["nickname"])
        if st is None:
            conn.execute(
                "INSERT OR IGNORE INTO league_state (group_code, nickname, tier, week_start, xp_baseline)"
                " VALUES (?, ?, 0, ?, ?)",
                (group_code, r["nickname"], monday, r["xp"]))
            out[r["nickname"]] = (0, 0)
        else:
            conn.execute(
                "UPDATE league_state SET tier = ?, week_start = ?, xp_baseline = ?, week_earned = ?"
                " WHERE group_code = ? AND nickname = ?",
                (st["tier"], st["week_start"], st["xp_baseline"], st["week_earned"],
                 group_code, r["nickname"]))
            out[r["nickname"]] = (st["tier"], max(st["week_earned"],
                                                  max(0, r["xp"] - st["xp_baseline"])))
    conn.commit()
    return out


@router.delete("/{code}/score")
def delete_score(code: str, nickname: str, request: Request):
    """Delete one player's row — the app's "delete my scores" path.
    A row posted WITH a parent token can only be deleted by that same
    parent; a row posted without a token (iOS app, or legacy) can be
    deleted by anyone holding the group code, as before."""
    conn = _db()
    try:
        parent = _optional_parent(conn, request)
        parent_id = parent["id"] if parent else None
        row = conn.execute(
            "SELECT parent_id FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
            (code.strip().upper(), nickname.strip()),
        ).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="Score not found")
        if row["parent_id"] and row["parent_id"] != parent_id:
            raise HTTPException(status_code=403, detail="Only the parent who posted this score can delete it")
        conn.execute(
            "DELETE FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
            (code.strip().upper(), nickname.strip()),
        )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


@router.delete("/{code}/member")
def kick_member(code: str, nickname: str, request: Request):
    """Kick a member out of the group. Only the group owner or a
    co-leader may kick, and only the owner may kick a co-leader.
    Nobody may kick the owner or themselves (use Leave for that).
    The kick deletes the member's scores, strips their co-leader
    status if any, and records them so they can't rejoin."""
    code = code.strip().upper()
    nickname = nickname.strip()
    if not nickname:
        raise HTTPException(status_code=400, detail="Nickname is required")
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        caller_id = parent["id"]
        if not conn.execute("SELECT 1 FROM groups WHERE code = ?", (code,)).fetchone():
            raise HTTPException(status_code=404, detail="Group code not found")
        owner_id = _group_owner(conn, code)
        if not _is_group_leader(conn, code, caller_id):
            raise HTTPException(status_code=403, detail="Only the group leader or a co-leader can remove members")
        target_row = conn.execute(
            "SELECT nickname, parent_id FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
            (code, nickname),
        ).fetchone()
        if not target_row:
            raise HTTPException(status_code=404, detail="That player isn't in this group")
        target_nick = target_row["nickname"]
        target_parent_id = target_row["parent_id"]
        if target_parent_id and target_parent_id == owner_id:
            raise HTTPException(status_code=403, detail="The group leader can't be removed")
        if target_parent_id and target_parent_id == caller_id:
            raise HTTPException(status_code=400, detail="You can't remove yourself — use Leave instead")
        if caller_id != owner_id and _is_group_admin(conn, code, target_parent_id or ""):
            raise HTTPException(status_code=403, detail="Only the group leader can remove a co-leader")
        conn.execute(
            "DELETE FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
            (code, nickname),
        )
        if target_parent_id:
            conn.execute(
                "DELETE FROM group_admins WHERE group_code = ? AND parent_id = ?",
                (code, target_parent_id),
            )
        conn.execute(
            "INSERT OR REPLACE INTO group_kicks (group_code, kicked_parent_id, kicked_nickname, kicked_by_parent_id, created_at) VALUES (?, ?, ?, ?, ?)",
            (code, target_parent_id, target_nick.upper(), caller_id, time.time()),
        )
        conn.commit()
        return {"ok": True, "kicked": target_nick}
    finally:
        conn.close()


class AdminIn(BaseModel):
    nickname: str = Field(..., min_length=1, max_length=20)


@router.post("/{code}/admins")
def promote_admin(code: str, body: AdminIn, request: Request):
    """Make a member a co-leader. Only the group owner may promote.
    The member must already be on the board and must have a parent
    account (an anonymous row can't be promoted — there's no account
    to grant the role to)."""
    code = code.strip().upper()
    nickname = body.nickname.strip()
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        caller_id = parent["id"]
        if not conn.execute("SELECT 1 FROM groups WHERE code = ?", (code,)).fetchone():
            raise HTTPException(status_code=404, detail="Group code not found")
        owner_id = _group_owner(conn, code)
        if caller_id != owner_id:
            raise HTTPException(status_code=403, detail="Only the group leader can make co-leaders")
        target_parent_id = _member_parent_id(conn, code, nickname)
        if target_parent_id is None:
            row = conn.execute(
                "SELECT 1 FROM scores WHERE group_code = ? AND nickname = ? COLLATE NOCASE",
                (code, nickname),
            ).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="That player isn't in this group")
            raise HTTPException(status_code=422, detail="That player needs a parent account to be a co-leader")
        if target_parent_id == owner_id:
            # The target is in the leader's own family: either the
            # leader themself, or a sibling who shares the owner's
            # parent account. Either way they're already covered by
            # the leader's role, so there's nothing to promote — but
            # say which one it is, so it doesn't read as a bug (a
            # sibling with no crown would otherwise get told they
            # "are the leader").
            owner_nick = _owner_nickname(conn, code)
            if owner_nick and nickname.strip().lower() == owner_nick.lower():
                raise HTTPException(status_code=400, detail="The group leader is already the leader")
            raise HTTPException(status_code=400, detail="That player is part of the group leader's family — they're already a leader")
        conn.execute(
            "INSERT OR IGNORE INTO group_admins (group_code, parent_id, created_at) VALUES (?, ?, ?)",
            (code, target_parent_id, time.time()),
        )
        conn.commit()
        return {"ok": True, "admin": nickname}
    finally:
        conn.close()


@router.delete("/{code}/admins")
def demote_admin(code: str, nickname: str, request: Request):
    """Remove a co-leader. Only the group owner may demote. The player
    stays in the group as a regular member — this only strips the role."""
    code = code.strip().upper()
    nickname = nickname.strip()
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        caller_id = parent["id"]
        if not conn.execute("SELECT 1 FROM groups WHERE code = ?", (code,)).fetchone():
            raise HTTPException(status_code=404, detail="Group code not found")
        owner_id = _group_owner(conn, code)
        if caller_id != owner_id:
            raise HTTPException(status_code=403, detail="Only the group leader can remove co-leaders")
        target_parent_id = _member_parent_id(conn, code, nickname)
        if target_parent_id is None:
            raise HTTPException(status_code=404, detail="That player isn't in this group")
        conn.execute(
            "DELETE FROM group_admins WHERE group_code = ? AND parent_id = ?",
            (code, target_parent_id),
        )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


@router.post("/{code}/claim")
def claim_ownership(code: str, request: Request):
    """Claim ownership of an ownerless group. Only a member may claim,
    and only while the group has no owner (first come, first served).
    This is for groups created from the app before the owner was
    recorded (2026-12-05) — new groups already have an owner. The
    update is atomic (only when owner is still NULL) so two
    simultaneous claims can't both win."""
    code = code.strip().upper()
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        caller_id = parent["id"]
        group = conn.execute("SELECT owner_parent_id FROM groups WHERE code = ?", (code,)).fetchone()
        if not group:
            raise HTTPException(status_code=404, detail="Group code not found")
        if group["owner_parent_id"]:
            raise HTTPException(status_code=409, detail="This group already has a leader")
        # Only a member may claim it: a scores row posted with this
        # parent's token, or a child whose leaderboard identity points
        # here (covers rows posted anonymously before sign-in).
        member = conn.execute(
            "SELECT 1 FROM scores WHERE group_code = ? AND parent_id = ?",
            (code, caller_id),
        ).fetchone()
        if not member:
            member = conn.execute(
                "SELECT 1 FROM leaderboard_identity li JOIN children c ON c.id = li.child_id "
                "WHERE li.group_code = ? AND c.parent_id = ?",
                (code, caller_id),
            ).fetchone()
        if not member:
            raise HTTPException(status_code=403, detail="Only a member of this group can claim it")
        cur = conn.execute(
            "UPDATE groups SET owner_parent_id = ? WHERE code = ? AND owner_parent_id IS NULL",
            (caller_id, code),
        )
        if cur.rowcount == 0:
            raise HTTPException(status_code=409, detail="This group already has a leader")
        # Best-effort: record the claiming learner as the owner child
        # (crown fix, 2026-12-06) when exactly one child of this parent
        # has an identity in the group — the crown should sit on the
        # claimer, not on a sibling who posted first. When several do,
        # leave it NULL and the crown falls back to the parent lookup.
        crow = conn.execute(
            "SELECT li.child_id FROM leaderboard_identity li JOIN children c ON c.id = li.child_id "
            "WHERE li.group_code = ? AND c.parent_id = ?",
            (code, caller_id),
        ).fetchall()
        if len(crow) == 1:
            conn.execute(
                "UPDATE groups SET owner_child_id = ? WHERE code = ?",
                (crow[0]["child_id"], code),
            )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


class BlockIn(BaseModel):
    nickname: str = Field(..., min_length=1, max_length=20)


@router.post("/{code}/block")
def block_nickname(code: str, body: BlockIn, request: Request):
    """Block a nickname in this group: the signed-in parent stops
    seeing that player's row (and their reactions) on every device.
    Phase 2 of the 1.1 sync — the app UI and the report queue are
    Phase 4. Requires a parent session; anonymous callers get 401."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        nick = body.nickname.strip()
        if not nick:
            raise HTTPException(status_code=400, detail="Nickname is required")
        conn.execute(
            "INSERT OR IGNORE INTO blocks "
            "(blocker_parent_id, group_code, blocked_nickname, created_at) "
            "VALUES (?, ?, ?, ?)",
            (parent["id"], code.strip().upper(), nick, time.time()),
        )
        conn.commit()
        return {"ok": True, "blocked": nick}
    finally:
        conn.close()


@router.delete("/{code}/block")
def unblock_nickname(code: str, nickname: str, request: Request):
    """Undo a block."""
    conn = _db()
    try:
        parent = _parent_from_session(conn, request)
        conn.execute(
            "DELETE FROM blocks WHERE blocker_parent_id = ? AND group_code = ? "
            "AND blocked_nickname = ?",
            (parent["id"], code.strip().upper(), nickname.strip()),
        )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


@router.get("/{code}")
def get_rankings(code: str, request: Request):
    """Raw stats for every player in the group, XP-desc. The app sorts
    into the XP / Streak / Quiz / Missions boards client-side.
    A signed-in parent never sees nicknames they blocked (blocks
    table) — everyone else, including anonymous readers, sees the
    full board."""
    code = code.strip().upper()
    conn = _db()
    try:
        group = conn.execute("SELECT name FROM groups WHERE code = ?", (code,)).fetchone()
        if not group:
            raise HTTPException(status_code=404, detail="Group code not found")
        parent = _optional_parent(conn, request)
        blocked = set()
        if parent is not None:
            blocked = {
                r["blocked_nickname"]
                for r in conn.execute(
                    "SELECT blocked_nickname FROM blocks "
                    "WHERE blocker_parent_id = ? AND group_code = ?",
                    (parent["id"], code),
                ).fetchall()
            }
        rows = conn.execute(
            """SELECT s.nickname, s.xp, s.quiz_streak_best, s.quiz_correct_total,
                      s.missions_done, s.day_streak, s.updated_at,
                      ident.child_id AS streak_child_id,
                      st.count AS streak_count, st.last_day AS streak_last_day
               FROM scores s
               LEFT JOIN leaderboard_identity ident
                 ON ident.group_code = s.group_code
                AND ident.nickname = s.nickname COLLATE NOCASE
               LEFT JOIN streaks st ON st.child_id = ident.child_id
               WHERE s.group_code = ? ORDER BY s.xp DESC""",
            (code,),
        ).fetchall()
        rows = [r for r in rows if r["nickname"] not in blocked]
        rec_rows = conn.execute(
            "SELECT to_nickname, sticker, COUNT(*) AS n FROM reactions"
            " WHERE group_code = ? AND created_at > ?"
            " GROUP BY to_nickname, sticker",
            (code, time.time() - REACTION_WINDOW_SECONDS),
        ).fetchall()
        received = {}
        for rr in rec_rows:
            received.setdefault(rr["to_nickname"], {})[rr["sticker"]] = rr["n"]
        league_map = _league_sync(conn, code)
        # Roles (kick feature, 2026-12-05): who the leader and the
        # co-leaders are (by nickname, for badges), plus whether the
        # caller is the owner / a co-leader / kicked. Nicknames resolve
        # from the member's scores row; a leader who never posted has
        # no nickname yet and shows no badge.
        owner_id = _group_owner(conn, code)
        owner_nick = _owner_nickname(conn, code)
        admin_nicks = []
        for arow in conn.execute(
            "SELECT parent_id FROM group_admins WHERE group_code = ?", (code,)
        ).fetchall():
            nrow = conn.execute(
                "SELECT nickname FROM scores WHERE group_code = ? AND parent_id = ?",
                (code, arow["parent_id"]),
            ).fetchone()
            if nrow:
                admin_nicks.append(nrow["nickname"])
        caller_id = parent["id"] if parent is not None else None
        is_owner = bool(caller_id and owner_id and caller_id == owner_id)
        is_admin = bool(caller_id and _is_group_admin(conn, code, caller_id))
        kicked = False
        if caller_id:
            krow = conn.execute(
                "SELECT 1 FROM group_kicks WHERE group_code = ? AND kicked_parent_id = ?",
                (code, caller_id),
            ).fetchone()
            kicked = krow is not None
        return {
            "code": code,
            "name": group["name"],
            "owner_nickname": owner_nick,
            "has_owner": owner_id is not None,
            "admin_nicknames": admin_nicks,
            "is_owner": is_owner,
            "is_admin": is_admin,
            "kicked": kicked,
            "players": [
                {
                    "nickname": r["nickname"],
                    "xp": r["xp"],
                    "quiz_streak_best": r["quiz_streak_best"],
                    "quiz_correct_total": r["quiz_correct_total"],
                    "missions_done": r["missions_done"],
                    "day_streak": (_active_day_streak(r["streak_count"], r["streak_last_day"])
                                   if r["streak_child_id"] else r["day_streak"]), 
                    "reactions": received.get(r["nickname"], {}),
                    "league": {
                        "tier": LEAGUES[league_map.get(r["nickname"], (0, 0))[0]],
                        "tier_index": league_map.get(r["nickname"], (0, 0))[0],
                        "week_xp": league_map.get(r["nickname"], (0, 0))[1],
                    },
                }
                for r in rows
            ],
        }
    finally:
        conn.close()
