import Foundation

/// Daily caps for the SOLO games, enforced locally AND shared with
/// the server (audit #7): every award pushes the cap to
/// POST /accounts/children/{id}/games, and SyncEngine.merge() seeds
/// the local caps from the server, so the web and the app draw from
/// the same daily cap. The server's 2,000 XP/day global cap is the
/// backstop, enforced on sync.
///
/// The Phase 1 economy (approved 2026-12-02) sets a per-game daily
/// cap for each solo game:
/// - Chess (vs AI): win +10 / finish +2, max 3 paid games/day.
/// - Memory Match: +15 sharp (finish in <= pairs+3 moves) / +10,
///   max 3 paid games/day. Best = fewest moves.
/// - Word Scramble: +5 clean / +2 after a miss per word,
///   30 XP/day cap.
/// - Balloon Pop: +2/pop (1 if the target was missed), max 3 paid
///   games/day. Paid slot claimed at game start, per-pop XP recorded
///   at game end (claimPaidGame + recordXP).
/// - Bagh-Chal (vs AI): win +10 / finish +2, max 3 paid games/day.
/// - Fetch (My Ghar dog): +2/throw, max 5 paid throws/day.
///
/// Counts are keyed by the Eastern date (America/New_York), the
/// same day the server uses, so a cap resets at midnight Eastern.
enum SoloGameRewards {
    private static var easternDay: String {
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "America/New_York")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    private static func key(_ game: String, _ field: String) -> String {
        "ghar.solo.\(game).\(field).\(easternDay)"
    }

    /// The solo games whose daily caps sync to the server (audit #7).
    /// Balloon Pop, Bagh-Chal and Fetch joined the synced set with
    /// the #7 completion (2026-12-04): their caps were local-only
    /// before, so the web and the app each had a separate daily cap.
    /// Places joined with its 75 XP/day cap (audit R4).
    static let syncedGames = ["chess", "memory", "scramble", "places", "balloon", "baghchal", "fetch"]

    /// Today's Eastern date — the server's canonical day key.
    static var todayEastern: String { easternDay }

    /// Push this game's daily cap to the server (POST
    /// /accounts/children/{id}/games). Fire-and-forget: the local cap
    /// is the source of truth until the server confirms it, and the
    /// next sync re-pushes. No-op when not signed in (no child id) —
    /// the live 1.0.1 app has no sign-in, so caps stay local-only
    /// until 1.1.
    static func pushCapToServer(game: String) {
        let paid = paidGamesToday(game)
        let xp = xpPaidToday(game)
        let day = easternDay
        Task {
            await SyncEngine.shared.pushGameCap(game: game, paid: paid, xpToday: xp, day: day)
        }
    }

    /// Seed the local daily cap from the server's value (max-merge).
    /// Only when the server's day is today (Eastern) — a stale day is
    /// a previous day's cap, not today's.
    static func seedFromServer(game: String, day: String, paid: Int, xpToday: Int) {
        guard day == easternDay else { return }
        let d = UserDefaults.standard
        d.set(max(d.integer(forKey: key(game, "paid")), max(paid, 0)), forKey: key(game, "paid"))
        d.set(max(d.integer(forKey: key(game, "xp")), max(xpToday, 0)), forKey: key(game, "xp"))
    }

    /// Paid games finished today for this game.
    static func paidGamesToday(_ game: String) -> Int {
        UserDefaults.standard.integer(forKey: key(game, "paid"))
    }

    /// XP paid today for this game (Scramble's 30/day cap).
    static func xpPaidToday(_ game: String) -> Int {
        UserDefaults.standard.integer(forKey: key(game, "xp"))
    }

    /// Awards XP for a finished solo game, respecting the game's
    /// daily cap. Returns the XP actually paid (0 when the cap is
    /// already hit). `maxPaidGames` is the paid-games cap (0 =
    /// no games cap, use the XP cap instead); `maxXP` is the XP
    /// cap for the day (0 = no XP cap).
    ///
    /// The XP is added to the spendable balance (ghar.xp.total)
    /// immediately, like every other solo game in the app; the
    /// sync carries it to the server, where the 2,000/day global
    /// cap clamps it.
    @discardableResult
    static func award(game: String, xp: Int, maxPaidGames: Int, maxXP: Int = 0) -> Int {
        guard xp > 0 else { return 0 }
        if maxPaidGames > 0 && paidGamesToday(game) >= maxPaidGames { return 0 }
        var pay = xp
        if maxXP > 0 {
            pay = min(pay, maxXP - xpPaidToday(game))
            guard pay > 0 else { return 0 }
        }
        let d = UserDefaults.standard
        d.set(d.integer(forKey: "ghar.xp.total") + pay, forKey: "ghar.xp.total")
        d.set(paidGamesToday(game) + 1, forKey: key(game, "paid"))
        d.set(xpPaidToday(game) + pay, forKey: key(game, "xp"))
        // Share the cap with the server (audit #7): the web and the app
        // draw from the same daily cap, so a cap used on one surface is
        // respected on the other.
        pushCapToServer(game: game)
        return pay
    }

    /// Claim one paid-game slot for this game, without paying XP yet.
    /// Balloon Pop decides paid-ness at game START (a started game
    /// counts, so quitting mid-game cannot dodge the cap) but its XP
    /// lands per pop during the game. Returns true when a slot was
    /// available and is now claimed. The slot is pushed to the server
    /// immediately, so the web sees the game as used.
    static func claimPaidGame(game: String, maxPaidGames: Int) -> Bool {
        guard paidGamesToday(game) < maxPaidGames else { return false }
        let d = UserDefaults.standard
        d.set(paidGamesToday(game) + 1, forKey: key(game, "paid"))
        pushCapToServer(game: game)
        return true
    }

    /// Record XP that the caller already added to the balance
    /// (Balloon Pop's per-pop XP) against this game's daily XP
    /// total, and push the cap to the server. Does NOT touch
    /// ghar.xp.total — the caller already added it.
    static func recordXP(game: String, xp: Int) {
        guard xp > 0 else { return }
        let d = UserDefaults.standard
        d.set(xpPaidToday(game) + xp, forKey: key(game, "xp"))
        pushCapToServer(game: game)
    }
}
