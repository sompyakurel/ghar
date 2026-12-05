"""
Friend games — asynchronous play between learners in the same
leaderboard group (website, added 2026-11-12 at Som's direction).

Two families, one table:
- Board games (chess, Bagh-Chal): one shared board on the server,
  players alternate moves whenever they sign in. The server is the
  referee — chess moves are validated with python-chess, Bagh-Chal
  moves with a server port of the page's own engine — so a tampered
  client cannot invent a position.
- Duels (quiz, balloon pop, memory match, word scramble, places
  quiz): the server issues BOTH players the identical challenge
  (same questions / board / word set, generated and stored at
  challenge time), each plays their own run, the server compares
  score, then time. This is the ghost-duel design from the app
  roadmap, generalised.

House rules baked in (Som's standing decisions):
- Opponents come only from the learner's own leaderboard group —
  the group code is the friends list. No strangers, no public lobby.
- No chat anywhere. Nicknames (never real names) are the only
  identity shown, read from leaderboard_identity.
- The loser loses nothing. Rewards are small and positive only:
  winner +10 XP, the other finisher +2, a draw +5 each. Rewards are
  granted as claimable rows (game_rewards); the client applies them
  through the normal XP push, so XP stays single-sourced.
- A game with no move/submission for 7 days closes as abandoned
  (checked lazily on list/read — no scheduler exists or is needed).
- Deleting a child or account deletes their games and rewards
  (accounts.py cascades call into these tables; parents can read
  their own children's games through the same list/detail endpoints
  used by the dashboard).
"""
import json
import random
import secrets
import sqlite3
import time
from pathlib import Path

from fastapi import APIRouter, HTTPException, Request
from pydantic import BaseModel

from .accounts import _db, _effective_unlocked, _parent_from_session, _child_of_parent
from .push import send_push

router = APIRouter(prefix="/accounts", tags=["friend-games"])

BOARD_GAMES = {"chess", "baghchal"}

# Display names for push notifications, player-directed: the
# notification lands on the player's own phone, so it says 'your
# turn', never 'your child's turn'.
GAME_DISPLAY = {"quiz": "Quiz Blitz", "balloon": "Balloon Pop",
                "memory": "Memory Match", "scramble": "Scramble",
                "places": "Places Quiz", "chess": "Chess",
                "baghchal": "Bagh-Chal"}
DUEL_GAMES = {"quiz", "balloon", "memory", "scramble", "places"}
ALL_GAMES = BOARD_GAMES | DUEL_GAMES

# Free tier plays only these duels; chess, baghchal, scramble and
# places need Premium on both sides (enforced in create_game).
FREE_DUEL_GAMES = {"balloon", "memory", "quiz"}

WIN_XP = 10
FINISH_XP = 2
DRAW_XP = 5
MAX_ACTIVE_PER_CHILD = 25
ABANDON_AFTER_SECONDS = 7 * 86400

# Score ceilings per duel game — a submission above the ceiling is a
# tampered client, not a prodigy.
DUEL_MAX_SCORE = {"quiz": 5, "balloon": 8, "scramble": 6, "memory": 800, "places": 8}
DUEL_MAX_TIME_MS = 30 * 60 * 1000

# Places the Places Quiz draws from (map-data.js pins + landmarks —
# the same list places-quiz.html builds its questions from).
PLACE_IDS = [
    "kathmandu", "pokhara", "chitwan", "rara", "janaki", "sagarmatha",
    "kanchenjunga", "ilam", "koshitappu", "janakpurponds", "parsa",
    "saptari", "swayambhu", "pashupatinath", "bhaktapur", "phewa",
    "annapurna", "muktinath", "lumbini", "mayadevi", "bardiya",
    "phoksundo", "karnaliriver", "sinja", "khaptad", "shuklaphanta",
    "ghodaghodi",
]

PACK_PATH = Path(__file__).parent / "data" / "web-nepal-v1.json"
_pack_words = None


def _words():
    global _pack_words
    if _pack_words is None:
        raw = json.loads(PACK_PATH.read_text(encoding="utf-8"))
        _pack_words = [w for deck in raw["decks"] for w in deck["words"]]
    return _pack_words


def _gdb() -> sqlite3.Connection:
    conn = _db()
    conn.execute(
        """CREATE TABLE IF NOT EXISTS friend_games (
               id TEXT PRIMARY KEY,
               kind TEXT NOT NULL,
               game TEXT NOT NULL,
               group_code TEXT NOT NULL,
               challenger TEXT NOT NULL,
               opponent TEXT NOT NULL,
               state TEXT NOT NULL DEFAULT '{}',
               turn TEXT,
               challenger_result TEXT,
               opponent_result TEXT,
               status TEXT NOT NULL DEFAULT 'active',
               winner TEXT,
               end_reason TEXT,
               created_at REAL NOT NULL,
               updated_at REAL NOT NULL)"""
    )
    fg_cols = [r["name"] for r in conn.execute("PRAGMA table_info(friend_games)").fetchall()]
    if fg_cols and "rematch_of" not in fg_cols:
        conn.execute("ALTER TABLE friend_games ADD COLUMN rematch_of TEXT")
    if fg_cols and "end_reason" not in fg_cols:
        conn.execute("ALTER TABLE friend_games ADD COLUMN end_reason TEXT")
    conn.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_fg_rematch_of"
        " ON friend_games(rematch_of) WHERE rematch_of IS NOT NULL"
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS game_rewards (
               child_id TEXT NOT NULL,
               game_id TEXT NOT NULL,
               xp INTEGER NOT NULL,
               claimed INTEGER NOT NULL DEFAULT 0,
               created_at REAL NOT NULL,
               PRIMARY KEY (child_id, game_id))"""
    )
    conn.commit()
    return conn


# ------------------------------------------------------------------
# Identity / group helpers
# ------------------------------------------------------------------

def _identity(conn, child_id):
    return conn.execute(
        "SELECT group_code, nickname FROM leaderboard_identity WHERE child_id = ?",
        (child_id,),
    ).fetchone()


def _nickname(conn, child_id):
    row = _identity(conn, child_id)
    return (row["nickname"] if row else "") or "Learner"


def _notify_game(conn, to_child_id, actor_child_id, title, body, game_id, kind, game):
    """Send a duel-game push to one child's parent's devices (2026-12-04).

    The notification is player-directed — it lands on the player's own
    phone, so the copy says 'your turn', never 'your child's turn'.
    It only fires when that parent opted into game notifications
    (parent_prefs.game_notify); a parent who never opted in, or who
    only has streak reminders on, gets nothing. Same-parent games
    (two children of one parent) never notify — that would ping the
    parent about their own child's game. A push failure never fails
    the game action that triggered it; dead tokens are deleted like
    the streak sender does. Call AFTER the game row is committed.
    """
    try:
        row = conn.execute(
            "SELECT parent_id FROM children WHERE id = ?", (to_child_id,)
        ).fetchone()
        if not row:
            return
        actor = conn.execute(
            "SELECT parent_id FROM children WHERE id = ?", (actor_child_id,)
        ).fetchone()
        if actor and actor["parent_id"] == row["parent_id"]:
            return  # Same parent, same device — no ping about your own game.
        pref = conn.execute(
            "SELECT game_notify FROM parent_prefs WHERE parent_id = ?",
            (row["parent_id"],),
        ).fetchone()
        if not pref or not pref["game_notify"]:
            return
        tokens = conn.execute(
            "SELECT token, sandbox FROM device_tokens WHERE parent_id = ?",
            (row["parent_id"],),
        ).fetchall()
        for t in tokens:
            try:
                res = send_push(t["token"], bool(t["sandbox"]), title, body,
                                data={"game_id": game_id, "kind": kind, "game": game,
                                      "child_id": to_child_id})
            except Exception:
                continue
            if res.get("dead"):
                conn.execute("DELETE FROM device_tokens WHERE token = ?", (t["token"],))
        conn.commit()
    except Exception:
        return


def _grant_reward(conn, child_id, game_id, xp):
    if xp <= 0:
        return
    # Family games are for fun, not farming (audit H1, 2026-11-13):
    # when both players belong to the SAME parent account, no XP is
    # minted at all. Otherwise one account could deal games between
    # its own children all day - win, resign, rematch - and print XP
    # up to the daily cap without ever playing an outsider.
    game = conn.execute(
        "SELECT challenger, opponent FROM friend_games WHERE id = ?", (game_id,)
    ).fetchone()
    if game:
        parents = [r["parent_id"] for r in conn.execute(
            "SELECT parent_id FROM children WHERE id IN (?, ?)",
            (game["challenger"], game["opponent"]),
        ).fetchall()]
        if len(parents) == 2 and parents[0] == parents[1]:
            return
    conn.execute(
        "INSERT OR IGNORE INTO game_rewards (child_id, game_id, xp, claimed, created_at)"
        " VALUES (?, ?, ?, 0, ?)",
        (child_id, game_id, xp, time.time()),
    )


def _finish(conn, game, winner, reason=None):
    """winner: a child_id, 'draw', or None (abandon). Sets status and
    grants the XP rewards. Caller commits. reason records HOW the
    game ended ('resign' when a player resigns) so clients can say
    why the match was won; None means a normal win / abandon."""
    gid = game["id"]
    conn.execute(
        "UPDATE friend_games SET status = ?, winner = ?, end_reason = ?, turn = NULL, updated_at = ? WHERE id = ?",
        ("finished" if winner is not None else "abandoned", winner, reason, time.time(), gid),
    )
    if winner == "draw":
        _grant_reward(conn, game["challenger"], gid, DRAW_XP)
        _grant_reward(conn, game["opponent"], gid, DRAW_XP)
    elif winner is not None:
        loser = game["opponent"] if winner == game["challenger"] else game["challenger"]
        _grant_reward(conn, winner, gid, WIN_XP)
        _grant_reward(conn, loser, gid, FINISH_XP)


def _sweep_abandoned(conn, child_id):
    """Lazily close this child's stale active games (7 days quiet)."""
    cutoff = time.time() - ABANDON_AFTER_SECONDS
    rows = conn.execute(
        "SELECT * FROM friend_games WHERE status = 'active' AND updated_at < ?"
        " AND (challenger = ? OR opponent = ?)",
        (cutoff, child_id, child_id),
    ).fetchall()
    for game in rows:
        conn.execute(
            "UPDATE friend_games SET status = 'abandoned', turn = NULL WHERE id = ?",
            (game["id"],),
        )
        # A duel one player completed still pays that player their
        # finishing XP — they did their part.
        if game["kind"] == "duel":
            for who, col in (("challenger", "challenger_result"), ("opponent", "opponent_result")):
                if game[col]:
                    _grant_reward(conn, game[who], game["id"], FINISH_XP)
    if rows:
        conn.commit()


def _get_game(conn, game_id, child_id):
    game = conn.execute("SELECT * FROM friend_games WHERE id = ?", (game_id,)).fetchone()
    if not game or child_id not in (game["challenger"], game["opponent"]):
        raise HTTPException(status_code=404, detail="Game not found")
    return game


def _public(conn, game, viewer, detail=False):
    me = viewer
    opp = game["opponent"] if me == game["challenger"] else game["challenger"]
    my_result = game["challenger_result"] if me == game["challenger"] else game["opponent_result"]
    opp_result = game["opponent_result"] if me == game["challenger"] else game["challenger_result"]
    state = json.loads(game["state"] or "{}")
    winner = game["winner"]
    out = {
        "id": game["id"],
        "kind": game["kind"],
        "game": game["game"],
        "status": game["status"],
        "opponent": {"child_id": opp, "nickname": _nickname(conn, opp)},
        "my_turn": game["status"] == "active" and game["turn"] == me,
        "winner": (None if winner is None else
                   "draw" if winner == "draw" else
                   "me" if winner == me else "opponent"),
        "end_reason": game["end_reason"] if "end_reason" in game.keys() else None,
        "created_at": game["created_at"],
        "updated_at": game["updated_at"],
    }
    if game["kind"] == "board":
        sides = state.get("sides") or {}
        for side, cid in sides.items():
            if cid == me:
                out["my_side"] = side
    else:
        out["i_played"] = my_result is not None
        out["opponent_played"] = opp_result is not None
        if my_result:
            out["my_result"] = json.loads(my_result)
        # The opponent's score stays hidden until the viewer has
        # played too (or the game is over) — no anchoring.
        if opp_result and (my_result or game["status"] != "active"):
            out["opponent_result"] = json.loads(opp_result)
    if detail:
        out["state"] = state
    return out


# ------------------------------------------------------------------
# Friends + game creation
# ------------------------------------------------------------------

@router.get("/children/{child_id}/friends")
def list_friends(child_id: str, request: Request):
    conn = _gdb()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        ident = _identity(conn, child_id)
        if not ident or not ident["group_code"]:
            return {"group_code": "", "group_name": "", "members": []}
        rows = conn.execute(
            "SELECT child_id, nickname FROM leaderboard_identity WHERE group_code = ?"
            " ORDER BY nickname COLLATE NOCASE",
            (ident["group_code"],),
        ).fetchall()
        return {
            "group_code": ident["group_code"],
            "group_name": ident["group_name"] if "group_name" in ident.keys() else "",
            "members": [
                {"child_id": r["child_id"], "nickname": r["nickname"],
                 "is_me": r["child_id"] == child_id}
                for r in rows
            ],
        }
    finally:
        conn.close()


class CreateGameIn(BaseModel):
    opponent_child_id: str
    game: str
    side: str | None = None  # challenger's side for board games
    question_count: int | None = None  # Quiz Blitz duels: 5 or 10


def _initial_state(game, challenger, opponent, side, question_count=None):
    rng = random.Random(secrets.randbits(64))
    if game == "chess":
        if side not in ("white", "black"):
            side = rng.choice(["white", "black"])
        sides = {"white": challenger, "black": opponent} if side == "white" \
            else {"white": opponent, "black": challenger}
        return {"fen": "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1",
                "moves": [], "sides": sides}, sides["white"]
    if game == "baghchal":
        if side not in ("goats", "tigers"):
            side = rng.choice(["goats", "tigers"])
        sides = {"goats": challenger, "tigers": opponent} if side == "goats" \
            else {"goats": opponent, "tigers": challenger}
        board = {f"{r},{c}": "empty" for r in range(5) for c in range(5)}
        for r, c in ((0, 0), (0, 4), (4, 0), (4, 4)):
            board[f"{r},{c}"] = "tiger"
        return {"board": board, "goats_in_hand": 20, "captured": 0,
                "plies": 0, "sides": sides}, sides["goats"]
    # Duels: the server builds the identical challenge for both.
    words = _words()
    def pick_words(n, min_rom_len=0):
        pool = [w for w in words if len(w.get("romanized") or "") >= min_rom_len]
        return rng.sample(pool, n)
    def choices_for(target, n):
        others = rng.sample([w for w in words if w["id"] != target["id"]], n - 1)
        ch = [target["id"]] + [w["id"] for w in others]
        rng.shuffle(ch)
        return ch
    if game == "quiz":
        payload = {"questions": [{"word": w["id"], "choices": choices_for(w, 4)}
                                 for w in pick_words(question_count or 5)]}
    elif game == "balloon":
        payload = {"rounds": [{"word": w["id"], "choices": choices_for(w, 5)}
                              for w in pick_words(8)]}
    elif game == "scramble":
        qs = []
        for w in pick_words(6, min_rom_len=4):
            letters = list(w["romanized"])
            scrambled = letters[:]
            for _ in range(10):
                rng.shuffle(scrambled)
                if scrambled != letters:
                    break
            qs.append({"word": w["id"], "scrambled": "".join(scrambled)})
        payload = {"words": qs}
    elif game == "memory":
        # Memory Match pairs a picture card with a word card, so only
        # words that HAVE a picture (and audio, the solo game's own
        # "playable" rule) may enter a duel layout — numbers, colours,
        # phrases and songs have none and rendered as blank cards
        # (Som, 2026-11-13: "some don't have pics — 22 didn't").
        pool = [w for w in words if w.get("image") and w.get("has_audio")]
        chosen = [w["id"] for w in rng.sample(pool, 8)]
        layout = chosen * 2
        rng.shuffle(layout)
        payload = {"layout": layout}
    elif game == "places":
        chosen = rng.sample(PLACE_IDS, 8)
        payload = {"questions": [
            {"place": pid,
             "choices": _shuffled(rng, [pid] + rng.sample([p for p in PLACE_IDS if p != pid], 3))}
            for pid in chosen]}
    else:  # pragma: no cover
        raise HTTPException(status_code=400, detail="Unknown game")
    return {"payload": payload}, None


def _shuffled(rng, items):
    out = items[:]
    rng.shuffle(out)
    return out


@router.post("/children/{child_id}/friend-games")
def create_game(child_id: str, body: CreateGameIn, request: Request):
    conn = _gdb()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        if body.game not in ALL_GAMES:
            raise HTTPException(status_code=400, detail="Unknown game")
        if body.opponent_child_id == child_id:
            raise HTTPException(status_code=400, detail="You can't play yourself")
        mine = _identity(conn, child_id)
        theirs = _identity(conn, body.opponent_child_id)
        if (not mine or not theirs or not mine["group_code"]
                or mine["group_code"] != theirs["group_code"]):
            raise HTTPException(status_code=403,
                                detail="You can only play friends in your leaderboard group")
        # Premium gate (Gemini audit #2): the free tier plays only
        # balloon, memory and quiz duels. Chess, Bagh-Chal, Scramble
        # and Places need Premium on BOTH sides — the challenger's
        # parent and the opponent's parent. Enforced here, not just
        # in the client's hub: a free account could otherwise create
        # a paid game by calling this endpoint directly.
        if body.game not in FREE_DUEL_GAMES:
            if not _effective_unlocked(parent)[0]:
                raise HTTPException(status_code=403,
                                    detail="This game needs Premium — unlock Ghar to play it")
            opp_row = conn.execute(
                "SELECT parent_id FROM children WHERE id = ?",
                (body.opponent_child_id,),
            ).fetchone()
            if opp_row:
                opp_parent = conn.execute(
                    "SELECT * FROM parents WHERE id = ?", (opp_row["parent_id"],)
                ).fetchone()
                if opp_parent and not _effective_unlocked(opp_parent)[0]:
                    raise HTTPException(status_code=403,
                                        detail="Your friend needs Premium to play this game")
        active = conn.execute(
            "SELECT COUNT(*) AS n FROM friend_games WHERE status = 'active'"
            " AND (challenger = ? OR opponent = ?)",
            (child_id, child_id),
        ).fetchone()["n"]
        if active >= MAX_ACTIVE_PER_CHILD:
            raise HTTPException(status_code=429,
                                detail="Too many games going at once — finish some first")
        if body.game == "quiz" and (body.question_count or 5) not in (5, 10):
            raise HTTPException(status_code=422,
                                detail="Quiz duels are 5 or 10 questions")
        kind = "board" if body.game in BOARD_GAMES else "duel"
        state, turn = _initial_state(body.game, child_id, body.opponent_child_id,
                                     body.side, body.question_count)
        gid = "g_" + secrets.token_hex(8)
        now = time.time()
        conn.execute(
            "INSERT INTO friend_games (id, kind, game, group_code, challenger, opponent,"
            " state, turn, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'active', ?, ?)",
            (gid, kind, body.game, mine["group_code"], child_id, body.opponent_child_id,
             json.dumps(state), turn, now, now),
        )
        conn.commit()
        game = conn.execute("SELECT * FROM friend_games WHERE id = ?", (gid,)).fetchone()
        _notify_game(conn, body.opponent_child_id, child_id,
                     f"{_nickname(conn, child_id)} challenged you!",
                     f"{_nickname(conn, child_id)} wants a {GAME_DISPLAY.get(body.game, body.game)} duel. Tap to play!",
                     gid, "challenge", body.game)
        return _public(conn, game, child_id, detail=True)
    finally:
        conn.close()


@router.get("/children/{child_id}/friend-games")
def list_games(child_id: str, request: Request):
    conn = _gdb()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        _sweep_abandoned(conn, child_id)
        rows = conn.execute(
            "SELECT * FROM friend_games WHERE challenger = ? OR opponent = ?"
            " ORDER BY updated_at DESC LIMIT 100",
            (child_id, child_id),
        ).fetchall()
        return {"games": [_public(conn, g, child_id) for g in rows]}
    finally:
        conn.close()


@router.get("/children/{child_id}/friend-games/{game_id}")
def get_game(child_id: str, game_id: str, request: Request):
    conn = _gdb()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        _sweep_abandoned(conn, child_id)
        game = _get_game(conn, game_id, child_id)
        return _public(conn, game, child_id, detail=True)
    finally:
        conn.close()


# ------------------------------------------------------------------
# Chess (python-chess is the referee)
# ------------------------------------------------------------------

def _chess_apply(state, uci):
    try:
        import chess as pychess
    except ImportError:
        raise HTTPException(status_code=503, detail="Chess is not available on the server")
    board = pychess.Board(state["fen"])
    try:
        move = board.parse_uci(uci)
    except ValueError:
        raise HTTPException(status_code=422, detail="Illegal move")
    board.push(move)
    state["fen"] = board.fen()
    state["moves"].append(uci)
    winner = None
    if board.is_game_over(claim_draw=True):
        outcome = board.outcome(claim_draw=True)
        if outcome.winner is None:
            winner = "draw"
        else:
            winner = state["sides"]["white" if outcome.winner == pychess.WHITE else "black"]
    next_turn = None
    if winner is None:
        next_turn = state["sides"]["white" if board.turn == pychess.WHITE else "black"]
    return state, next_turn, winner


# ------------------------------------------------------------------
# Bagh-Chal (a faithful port of bagh-chal.html's engine)
# ------------------------------------------------------------------

def _bc_neighbors(r, c):
    out = []
    for dr, dc in ((-1, 0), (1, 0), (0, -1), (0, 1)):
        nr, nc = r + dr, c + dc
        if 0 <= nr < 5 and 0 <= nc < 5:
            out.append((nr, nc))
    if (r + c) % 2 == 0:
        for dr, dc in ((-1, -1), (-1, 1), (1, -1), (1, 1)):
            nr, nc = r + dr, c + dc
            if 0 <= nr < 5 and 0 <= nc < 5:
                out.append((nr, nc))
    return out


def _bc_tiger_moves(board):
    moves = []
    for r in range(5):
        for c in range(5):
            if board[f"{r},{c}"] != "tiger":
                continue
            for qr, qc in _bc_neighbors(r, c):
                cell = board[f"{qr},{qc}"]
                if cell == "empty":
                    moves.append(((r, c), (qr, qc), None))
                elif cell == "goat":
                    lr, lc = qr + (qr - r), qc + (qc - c)
                    if 0 <= lr < 5 and 0 <= lc < 5 and board[f"{lr},{lc}"] == "empty":
                        moves.append(((r, c), (lr, lc), (qr, qc)))
    return moves


def _bc_goat_moves(board):
    moves = []
    for r in range(5):
        for c in range(5):
            if board[f"{r},{c}"] != "goat":
                continue
            for qr, qc in _bc_neighbors(r, c):
                if board[f"{qr},{qc}"] == "empty":
                    moves.append(((r, c), (qr, qc)))
    return moves


def _bc_point(v):
    """A board point is exactly [row, col] with integer coordinates.
    Malformed move payloads used to crash the referee with a 500
    (audit L2) - they now get the same 422 as an illegal move."""
    if (isinstance(v, (list, tuple)) and len(v) == 2
            and all(isinstance(x, int) and not isinstance(x, bool) for x in v)):
        return v
    raise HTTPException(status_code=422, detail="That move isn't shaped right")


def _bc_pair(v):
    if isinstance(v, (list, tuple)) and len(v) == 2:
        return _bc_point(v[0]), _bc_point(v[1])
    raise HTTPException(status_code=422, detail="That move isn't shaped right")


def _bc_apply(state, payload, mover_side):
    board = dict(state["board"])
    sides = state["sides"]
    if mover_side == "goats":
        if payload.get("pass"):
            if state["goats_in_hand"] > 0 or _bc_goat_moves(board):
                raise HTTPException(status_code=422, detail="You still have a move")
        elif "place" in payload:
            if state["goats_in_hand"] <= 0:
                raise HTTPException(status_code=422, detail="All goats are placed")
            r, c = _bc_point(payload["place"])
            if board.get(f"{r},{c}") != "empty":
                raise HTTPException(status_code=422, detail="That point is taken")
            board[f"{r},{c}"] = "goat"
            state["goats_in_hand"] -= 1
        elif "move" in payload:
            src, dst = _bc_pair(payload["move"])
            if tuple(dst) not in [m[1] for m in _bc_goat_moves(board) if m[0] == tuple(src)]:
                raise HTTPException(status_code=422, detail="Illegal goat move")
            board[f"{src[0]},{src[1]}"] = "empty"
            board[f"{dst[0]},{dst[1]}"] = "goat"
        else:
            raise HTTPException(status_code=422, detail="Missing move")
        state["plies"] += 1
        next_turn = sides["tigers"]
    else:  # tigers
        if "move" not in payload:
            raise HTTPException(status_code=422, detail="Missing move")
        src, dst = _bc_pair(payload["move"])
        match = [m for m in _bc_tiger_moves(board)
                 if m[0] == tuple(src) and m[1] == tuple(dst)]
        if not match:
            raise HTTPException(status_code=422, detail="Illegal tiger move")
        captured = match[0][2]
        board[f"{src[0]},{src[1]}"] = "empty"
        board[f"{dst[0]},{dst[1]}"] = "tiger"
        if captured:
            board[f"{captured[0]},{captured[1]}"] = "empty"
            state["captured"] += 1
        state["plies"] += 1
        next_turn = sides["goats"]
    state["board"] = board
    winner = None
    if state["captured"] >= 5:
        winner = sides["tigers"]
    elif not _bc_tiger_moves(board):
        winner = sides["goats"]
    elif state["plies"] >= 300:
        winner = "draw"
    return state, (None if winner is not None else next_turn), winner


# ------------------------------------------------------------------
# Moves, results, resign, rematch
# ------------------------------------------------------------------

class MoveIn(BaseModel):
    move: dict | str


@router.post("/children/{child_id}/friend-games/{game_id}/move")
def post_move(child_id: str, game_id: str, body: MoveIn, request: Request):
    conn = _gdb()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        game = _get_game(conn, game_id, child_id)
        if game["kind"] != "board" or game["status"] != "active":
            raise HTTPException(status_code=409, detail="This game isn't waiting for a move")
        if game["turn"] != child_id:
            raise HTTPException(status_code=409, detail="It's not your turn")
        state = json.loads(game["state"])
        if game["game"] == "chess":
            if not isinstance(body.move, str):
                raise HTTPException(status_code=422, detail="Chess moves are UCI strings")
            state, next_turn, winner = _chess_apply(state, body.move)
        else:
            if not isinstance(body.move, dict):
                raise HTTPException(status_code=422, detail="Bagh-Chal moves are objects")
            sides = state["sides"]
            mover_side = "goats" if sides["goats"] == child_id else "tigers"
            state, next_turn, winner = _bc_apply(state, body.move, mover_side)
        if winner is not None:
            conn.execute("UPDATE friend_games SET state = ? WHERE id = ?",
                         (json.dumps(state), game_id))
            _finish(conn, game, winner)
        else:
            conn.execute(
                "UPDATE friend_games SET state = ?, turn = ?, updated_at = ? WHERE id = ?",
                (json.dumps(state), next_turn, time.time(), game_id),
            )
        conn.commit()
        game = conn.execute("SELECT * FROM friend_games WHERE id = ?", (game_id,)).fetchone()
        other = game["opponent"] if child_id == game["challenger"] else game["challenger"]
        name = GAME_DISPLAY.get(game["game"], game["game"])
        me = _nickname(conn, child_id)
        if game["status"] == "finished":
            winner = game["winner"]
            if winner == "draw":
                _notify_game(conn, other, child_id, f"It's a draw in {name}!",
                             f"Your {name} game against {me} ended in a draw.",
                             game_id, "finished", game["game"])
            elif winner == other:
                _notify_game(conn, other, child_id, f"You won {name}!",
                             f"You beat {me} in {name}!",
                             game_id, "finished", game["game"])
            else:
                _notify_game(conn, other, child_id, f"{me} won the {name} game",
                             f"{me} beat you in {name}. Tap to see the board.",
                             game_id, "finished", game["game"])
        else:
            _notify_game(conn, other, child_id, f"Your turn in {name}!",
                         f"{me} just played in {name}. Your move!",
                         game_id, "turn", game["game"])
        return _public(conn, game, child_id, detail=True)
    finally:
        conn.close()


class ResultIn(BaseModel):
    score: int
    time_ms: int


@router.post("/children/{child_id}/friend-games/{game_id}/result")
def post_result(child_id: str, game_id: str, body: ResultIn, request: Request):
    conn = _gdb()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        game = _get_game(conn, game_id, child_id)
        if game["kind"] != "duel" or game["status"] != "active":
            raise HTTPException(status_code=409, detail="This duel isn't open")
        max_score = DUEL_MAX_SCORE[game["game"]]
        if game["game"] == "quiz":
            # The ceiling is this duel's own question count (5 or 10).
            try:
                qs = (json.loads(game["state"] or "{}").get("payload") or {}).get("questions") or []
                if qs:
                    max_score = len(qs)
            except Exception:
                pass
        if not (0 <= body.score <= max_score):
            raise HTTPException(status_code=422, detail="Score out of range")
        if not (0 <= body.time_ms <= DUEL_MAX_TIME_MS):
            raise HTTPException(status_code=422, detail="Time out of range")
        col = "challenger_result" if child_id == game["challenger"] else "opponent_result"
        if game[col]:
            raise HTTPException(status_code=409, detail="You've already played this duel")
        result = json.dumps({"score": body.score, "time_ms": body.time_ms})
        conn.execute(
            f"UPDATE friend_games SET {col} = ?, updated_at = ? WHERE id = ?",
            (result, time.time(), game_id),
        )
        conn.commit()
        game = conn.execute("SELECT * FROM friend_games WHERE id = ?", (game_id,)).fetchone()
        if game["challenger_result"] and game["opponent_result"]:
            a = json.loads(game["challenger_result"])
            b = json.loads(game["opponent_result"])
            if a["score"] != b["score"]:
                winner = game["challenger"] if a["score"] > b["score"] else game["opponent"]
            elif a["time_ms"] != b["time_ms"]:
                winner = game["challenger"] if a["time_ms"] < b["time_ms"] else game["opponent"]
            else:
                winner = "draw"
            _finish(conn, game, winner)
            conn.commit()
            game = conn.execute("SELECT * FROM friend_games WHERE id = ?", (game_id,)).fetchone()
        other = game["opponent"] if child_id == game["challenger"] else game["challenger"]
        name = GAME_DISPLAY.get(game["game"], game["game"])
        me = _nickname(conn, child_id)
        if game["status"] == "finished":
            winner = game["winner"]
            if winner == "draw":
                _notify_game(conn, other, child_id, f"It's a draw in {name}!",
                             f"Your {name} duel against {me} ended in a draw.",
                             game_id, "finished", game["game"])
            elif winner == other:
                _notify_game(conn, other, child_id, f"You won {name}!",
                             f"You beat {me} in {name}!",
                             game_id, "finished", game["game"])
            else:
                _notify_game(conn, other, child_id, f"{me} won the {name} duel",
                             f"{me} beat you in {name}. Tap to see the result.",
                             game_id, "finished", game["game"])
        else:
            _notify_game(conn, other, child_id, f"{me} finished {name}!",
                         f"{me} played their round — now it's your turn!",
                         game_id, "turn", game["game"])
        return _public(conn, game, child_id, detail=True)
    finally:
        conn.close()


@router.post("/children/{child_id}/friend-games/{game_id}/resign")
def resign(child_id: str, game_id: str, request: Request):
    conn = _gdb()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        game = _get_game(conn, game_id, child_id)
        if game["kind"] != "board" or game["status"] != "active":
            raise HTTPException(status_code=409, detail="Only an active board game can be resigned")
        winner = game["opponent"] if child_id == game["challenger"] else game["challenger"]
        _finish(conn, game, winner, reason="resign")
        conn.commit()
        game = conn.execute("SELECT * FROM friend_games WHERE id = ?", (game_id,)).fetchone()
        _notify_game(conn, winner, child_id,
                     f"{_nickname(conn, child_id)} resigned",
                     f"{_nickname(conn, child_id)} resigned from {GAME_DISPLAY.get(game['game'], game['game'])} — you won!",
                     game_id, "finished", game["game"])
        return _public(conn, game, child_id, detail=True)
    finally:
        conn.close()


@router.post("/children/{child_id}/friend-games/{game_id}/rematch")
def rematch(child_id: str, game_id: str, request: Request):
    conn = _gdb()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        game = _get_game(conn, game_id, child_id)
        if game["status"] == "active":
            raise HTTPException(status_code=409, detail="This game is still going")
        # One rematch per finished game, ever (audit H1): the old code
        # let a single finished game spawn unlimited new ones.
        already = conn.execute(
            "SELECT 1 FROM friend_games WHERE rematch_of = ?", (game_id,)
        ).fetchone()
        if already:
            raise HTTPException(status_code=409, detail="This game was already rematched")
        active = conn.execute(
            "SELECT COUNT(*) AS n FROM friend_games WHERE status = 'active'"
            " AND (challenger = ? OR opponent = ?)",
            (child_id, child_id),
        ).fetchone()["n"]
        if active >= MAX_ACTIVE_PER_CHILD:
            raise HTTPException(status_code=429,
                                detail="Too many games going at once — finish some first")
        other = game["opponent"] if child_id == game["challenger"] else game["challenger"]
        # Premium gate (Gemini audit follow-up): a rematch IS a new paid
        # game — create_game enforces the gate, but rematch never did,
        # so a refunded parent could rematch a Chess / Bagh-Chal /
        # Scramble / Places game for free. Same rule as create_game:
        # both parents effectively unlocked for non-free games.
        if game["game"] not in FREE_DUEL_GAMES:
            if not _effective_unlocked(parent)[0]:
                raise HTTPException(status_code=403,
                                    detail="This game needs Premium — unlock Ghar to play it")
            opp_row = conn.execute(
                "SELECT parent_id FROM children WHERE id = ?",
                (other,),
            ).fetchone()
            if opp_row:
                opp_parent = conn.execute(
                    "SELECT * FROM parents WHERE id = ?", (opp_row["parent_id"],)
                ).fetchone()
                if opp_parent and not _effective_unlocked(opp_parent)[0]:
                    raise HTTPException(status_code=403,
                                        detail="Your friend needs Premium to play this game")
        # Sides swap for board games: the rematch challenger takes the
        # side the other player had.
        side = None
        if game["kind"] == "board":
            old = json.loads(game["state"]).get("sides") or {}
            for s, cid in old.items():
                if cid == other:
                    side = s
        state, turn = _initial_state(game["game"], child_id, other, side)
        gid = "g_" + secrets.token_hex(8)
        now = time.time()
        try:
            conn.execute(
                "INSERT INTO friend_games (id, kind, game, group_code, challenger, opponent,"
                " state, turn, status, created_at, updated_at, rematch_of)"
                " VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'active', ?, ?, ?)",
                (gid, game["kind"], game["game"], game["group_code"], child_id, other,
                 json.dumps(state), turn, now, now, game_id),
            )
            conn.commit()
        except Exception:
            conn.rollback()
            raise HTTPException(status_code=409, detail="This game was already rematched")
        new_game = conn.execute("SELECT * FROM friend_games WHERE id = ?", (gid,)).fetchone()
        _notify_game(conn, other, child_id,
                     f"{_nickname(conn, child_id)} challenged you to a rematch!",
                     f"Rematch in {GAME_DISPLAY.get(game['game'], game['game'])} — tap to play!",
                     gid, "challenge", game["game"])
        return _public(conn, new_game, child_id, detail=True)
    finally:
        conn.close()


# ------------------------------------------------------------------
# XP rewards
# ------------------------------------------------------------------

@router.get("/children/{child_id}/game-rewards")
def get_rewards(child_id: str, request: Request):
    conn = _gdb()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        rows = conn.execute(
            "SELECT game_id, xp FROM game_rewards WHERE child_id = ? AND claimed = 0"
            " ORDER BY created_at",
            (child_id,),
        ).fetchall()
        return {"unclaimed": [{"game_id": r["game_id"], "xp": r["xp"]} for r in rows],
                "total": sum(r["xp"] for r in rows)}
    finally:
        conn.close()


class ClaimIn(BaseModel):
    game_ids: list[str]


@router.post("/children/{child_id}/game-rewards/claim")
def claim_rewards(child_id: str, body: ClaimIn, request: Request):
    conn = _gdb()
    try:
        parent = _parent_from_session(conn, request)
        _child_of_parent(conn, parent["id"], child_id)
        # Audit L5: the flip itself is the claim - a row only counts
        # toward the total when THIS call's conditional UPDATE is the
        # one that changed it, so two claims racing can never both
        # report the same XP.
        total = 0
        for gid in body.game_ids[:50]:
            row = conn.execute(
                "SELECT xp FROM game_rewards WHERE child_id = ? AND game_id = ? AND claimed = 0",
                (child_id, gid),
            ).fetchone()
            if row:
                cur = conn.execute(
                    "UPDATE game_rewards SET claimed = 1"
                    " WHERE child_id = ? AND game_id = ? AND claimed = 0",
                    (child_id, gid),
                )
                if cur.rowcount == 1:
                    total += row["xp"]
        conn.commit()
        return {"claimed_xp": total}
    finally:
        conn.close()
