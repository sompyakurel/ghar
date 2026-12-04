import Foundation
import AVFoundation

/// One retained player for duel word clips. A local AVPlayer is
/// deallocated the moment its function returns, which stops playback
/// — so the player lives here, statically, like DeckIntro's.
enum DuelAudio {
    private static var player: AVPlayer?

    /// Plays a word's recorded clip (audioUrl is the pack's
    /// "/audio/nepal-v1/…" path, resolved against the bundle base).
    static func play(audioUrl: String?) {
        guard let audioUrl, let url = URL(string: GharAPI.baseURLString + audioUrl) else { return }
        player?.pause()
        player = AVPlayer(url: url)
        player?.play()
    }

    static func stop() {
        player?.pause()
        player = nil
    }
}

/// Friend games — asynchronous play between learners in the same
/// leaderboard group. Two families:
///
/// - Board games (chess, baghchal): one shared board on the server,
///   players alternate moves whenever they sign in. The server is the
///   referee — chess moves are validated with python-chess — so a
///   tampered client cannot invent a position.
/// - Duels (quiz, balloon, memory, scramble, places): the server
///   issues BOTH players the identical challenge (same questions /
///   board / word set, generated and stored at challenge time), each
///   plays their own run, the server compares score, then time.
///
/// House rules (Som's standing decisions):
/// - Opponents come only from the learner's own leaderboard group.
/// - No chat anywhere. Nicknames (never real names) are the only
///   identity shown.
/// - The loser loses nothing. Winner +10 XP, the other finisher +2,
///   a draw +5 each. Rewards are claimable rows; the client applies
///   them through the normal XP push, so XP stays single-sourced.
/// - A game with no move/submission for 7 days closes as abandoned.
/// - Same-parent games mint NO XP (audit H1) — the server enforces
///   that; the client just claims whatever the server grants.
///
/// Free tier (Som's final rule, 2026-11-13): a free account may
/// START and JOIN only Balloon Pop, Memory Match and Quiz Blitz.
/// Chess, Bagh-Chal, Word Scramble and Places Quiz are premium at
/// both doors. Enforced client-side here (the server doesn't carry
/// the unlock flag); the website enforces the same rule in
/// friends.js (FREE_FRIEND_GAMES).
enum FriendGameKind: String, Decodable {
    case board, duel
}

enum FriendGameID: String, CaseIterable, Identifiable {
    case chess, baghchal, quiz, balloon, memory, scramble, places

    var id: String { rawValue }

    var name: String {
        switch self {
        case .chess: return "Chess"
        case .baghchal: return "Bagh-Chal"
        case .quiz: return "Quiz Blitz duel"
        case .balloon: return "Balloon Pop duel"
        case .memory: return "Memory Match duel"
        case .scramble: return "Word Scramble duel"
        case .places: return "Places Quiz duel"
        }
    }

    var icon: String {
        switch self {
        case .chess: return "♟️"
        case .baghchal: return "🐅"
        case .quiz: return "⚡"
        case .balloon: return "🎈"
        case .memory: return "🧠"
        case .scramble: return "🔤"
        case .places: return "🗺️"
        }
    }

    /// The three a free account may start AND join.
    var isFree: Bool {
        switch self {
        case .balloon, .memory, .quiz: return true
        case .chess, .baghchal, .scramble, .places: return false
        }
    }

    /// Board games alternate moves through the server; duels are
    /// each player playing their own run of the same challenge.
    var kind: FriendGameKind {
        switch self {
        case .chess, .baghchal: return .board
        case .quiz, .balloon, .memory, .scramble, .places: return .duel
        }
    }

    /// Side choices for board games (nil for duels). "random" is
    /// sent as nil — the server picks.
    var sideChoices: [(value: String, label: String)]? {
        switch self {
        case .chess:
            return [("random", "🎲 Random side"), ("white", "♔ I'll be White"), ("black", "♚ I'll be Black")]
        case .baghchal:
            return [("random", "🎲 Random side"), ("goats", "🐐 I'll be Goats"), ("tigers", "🐅 I'll be Tigers")]
        default:
            return nil
        }
    }

    /// Question-count choices for Quiz Blitz duels.
    var questionCounts: [Int]? {
        self == .quiz ? [5, 10] : nil
    }

    /// Does the app have a native view that can play this game?
    /// All seven games have native app views now (Balloon Pop,
    /// Bagh-Chal, Quiz Blitz and Places duels landed in 1.1).
    var isPlayableInApp: Bool {
        true
    }

    // Solo play lives in the Leaderboard's Games section now
    // (2026-12-03): every game has a solo version there, and the
    // hub is duels only. See LeaderboardView.gamesSection.
}

struct FriendMember: Decodable, Identifiable {
    let childId: String
    let nickname: String
    let isMe: Bool
    var id: String { childId }
}

struct FriendGameOpponent: Decodable {
    let childId: String
    let nickname: String
}

struct FriendGameResult: Decodable {
    let score: Int
    let timeMs: Int
}

/// A friend game, as the server returns it. `state` is present only
/// on the detail fetch / create / move / result responses.
struct FriendGame: Decodable, Identifiable {
    let id: String
    let kind: FriendGameKind
    let game: String
    let status: String // active | finished | abandoned
    let opponent: FriendGameOpponent
    let myTurn: Bool?
    let winner: String? // "me" | "opponent" | "draw" | nil
    let endReason: String? // "resign" when a player resigned, nil for a normal win
    let mySide: String?
    let iPlayed: Bool?
    let opponentPlayed: Bool?
    let myResult: FriendGameResult?
    let opponentResult: FriendGameResult?
    let state: FriendGameState?
    let createdAt: Double?
    let updatedAt: Double?

    var gameID: FriendGameID? { FriendGameID(rawValue: game) }

    /// The status line, matching the website's friends.js statusText.
    var statusText: String {
        let nick = opponent.nickname.isEmpty ? "your friend" : opponent.nickname
        if status == "abandoned" { return "💤 Closed — no play for 7 days" }
        if status == "finished" {
            if winner == "me" {
                return endReason == "resign" ? "🏆 You won — \(nick) resigned!" : "🏆 You won!"
            }
            if winner == "draw" { return "🤝 It's a draw" }
            return endReason == "resign" ? "🏆 \(nick) won — you resigned" : "🏆 \(nick) won"
        }
        if kind == .board { return (myTurn == true) ? "🟢 Your move" : "⏳ Waiting for \(nick)" }
        if iPlayed != true { return "⚔️ Your turn to play" }
        return "⏳ Waiting for \(nick) to play"
    }

    /// The score line for a duel where I have played.
    var scoreText: String {
        guard kind == .duel, let mine = myResult else { return "" }
        var s = "You: \(mine.score) · \(FriendGamesAPI.formatTime(mine.timeMs))"
        if let opp = opponentResult {
            s += " · \(opponent.nickname): \(opp.score) · \(FriendGamesAPI.formatTime(opp.timeMs))"
        }
        return s
    }
}

/// The server-side game state (detail only). Board games carry the
/// live position; duels carry the identical challenge payload.
struct FriendGameState: Decodable {
    // Board games (chess): FEN + UCI move list + sides.
    let fen: String?
    let moves: [String]?
    let sides: [String: String]?
    // Bagh-Chal: board + goats in hand + captured + plies.
    let board: [String: String]?
    let goatsInHand: Int?
    let captured: Int?
    let plies: Int?
    // Duels: the identical challenge for both players.
    let payload: FriendGamePayload?
}

struct FriendGamePayload: Decodable {
    // Quiz / balloon / places duels.
    let questions: [FriendGameQuestion]?
    let rounds: [FriendGameQuestion]?
    // Memory duel: 16 word ids (8 pairs, shuffled).
    let layout: [String]?
    // Scramble duel: 6 words with their scrambled letters.
    let words: [FriendGameScrambleWord]?
}

struct FriendGameQuestion: Decodable {
    let word: String?
    let place: String?
    let choices: [String]
}

struct FriendGameScrambleWord: Decodable {
    let word: String
    let scrambled: String
}

struct FriendGameList: Decodable {
    let games: [FriendGame]
}

struct FriendList: Decodable {
    let groupCode: String
    let groupName: String
    let members: [FriendMember]
}

struct GameRewards: Decodable {
    let unclaimed: [GameReward]
    let total: Int
}

struct GameReward: Decodable {
    let gameId: String
    let xp: Int
}

struct ClaimResponse: Decodable {
    let claimedXp: Int
}

enum FriendGamesAPI {
    private static func base(_ childId: String) -> String {
        "/accounts/children/\(childId)/friend-games"
    }

    /// 1.2s in the website's friends.js fmtTime: "12.3s".
    static func formatTime(_ ms: Int) -> String {
        String(format: "%.1fs", Double(ms) / 1000.0)
    }

    /// The free-tier gate (Som's final rule, 2026-11-13). A free
    /// account may only start/join Balloon Pop, Memory Match and
    /// Quiz Blitz. Everything else needs Premium.
    ///
    /// Takes `isUnlocked` as a parameter instead of reading
    /// PremiumManager directly: PremiumManager is @MainActor, and
    /// this API layer is not, so reading it here is a Swift 6
    /// error. Callers (SwiftUI views, which run on the Main Actor)
    /// pass PremiumManager.shared.isUnlocked.
    static func canPlay(_ game: FriendGameID, isUnlocked: Bool) -> Bool {
        game.isFree || isUnlocked
    }

    static func friends(childId: String) async throws -> FriendList {
        let data = try await AuthService.shared.authorizedData(
            path: "/accounts/children/\(childId)/friends", method: "GET", jsonBody: nil)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FriendList.self, from: data)
    }

    static func games(childId: String) async throws -> [FriendGame] {
        let data = try await AuthService.shared.authorizedData(
            path: base(childId), method: "GET", jsonBody: nil)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FriendGameList.self, from: data).games
    }

    static func get(childId: String, gameId: String) async throws -> FriendGame {
        let data = try await AuthService.shared.authorizedData(
            path: base(childId) + "/\(gameId)", method: "GET", jsonBody: nil)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FriendGame.self, from: data)
    }

    static func create(childId: String, opponentChildId: String, game: FriendGameID,
                       side: String?, questionCount: Int?, isUnlocked: Bool) async throws -> FriendGame {
        guard canPlay(game, isUnlocked: isUnlocked) else {
            throw AuthError.server("That friend game is part of Ghar Premium — on the free tier, friends play Balloon Pop, Memory Match and Quiz Blitz.")
        }
        var body: [String: Any] = ["opponent_child_id": opponentChildId, "game": game.rawValue]
        if let side, side != "random" { body["side"] = side }
        if let questionCount { body["question_count"] = questionCount }
        let data = try await AuthService.shared.authorizedData(
            path: base(childId), method: "POST",
            jsonBody: try JSONSerialization.data(withJSONObject: body))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FriendGame.self, from: data)
    }

    /// A board-game move. Chess takes a UCI string ("e2e4",
    /// "e7e8q"); Bagh-Chal takes a move object.
    static func move(childId: String, gameId: String, uci: String) async throws -> FriendGame {
        let body = try JSONSerialization.data(withJSONObject: ["move": uci])
        let data = try await AuthService.shared.authorizedData(
            path: base(childId) + "/\(gameId)/move", method: "POST", jsonBody: body)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FriendGame.self, from: data)
    }

    /// A Bagh-Chal move object. The server takes a dict for Bagh-Chal:
    /// goats place with {"place": [r, c]}, goats/tigers move with
    /// {"move": [[r1, c1], [r2, c2]]}, goats pass with {"pass": true}.
    /// (The String `move` above only fits chess UCI.)
    static func moveDict(childId: String, gameId: String, move: [String: Any]) async throws -> FriendGame {
        let body = try JSONSerialization.data(withJSONObject: ["move": move])
        let data = try await AuthService.shared.authorizedData(
            path: base(childId) + "/\(gameId)/move", method: "POST", jsonBody: body)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FriendGame.self, from: data)
    }

    /// A duel result: the score for this run and how long it took.
    /// The server compares score, then time, and finishes the game
    /// when both players have played.
    static func result(childId: String, gameId: String, score: Int, timeMs: Int) async throws -> FriendGame {
        let body = try JSONSerialization.data(withJSONObject: ["score": score, "time_ms": timeMs])
        let data = try await AuthService.shared.authorizedData(
            path: base(childId) + "/\(gameId)/result", method: "POST", jsonBody: body)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FriendGame.self, from: data)
    }

    static func resign(childId: String, gameId: String) async throws -> FriendGame {
        let data = try await AuthService.shared.authorizedData(
            path: base(childId) + "/\(gameId)/resign", method: "POST", jsonBody: Data())
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FriendGame.self, from: data)
    }

    static func rematch(childId: String, gameId: String) async throws -> FriendGame {
        let data = try await AuthService.shared.authorizedData(
            path: base(childId) + "/\(gameId)/rematch", method: "POST", jsonBody: Data())
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FriendGame.self, from: data)
    }

    /// Claim any XP this child has won in friend games and apply it
    /// the same way solo play does: bump the local total, then push
    /// it to the server (so it syncs). Returns the XP claimed.
    /// Mirrors the website's friends.js claimRewards.
    static func claimRewards(childId: String) async -> Int {
        do {
            let data = try await AuthService.shared.authorizedData(
                path: "/accounts/children/\(childId)/game-rewards", method: "GET", jsonBody: nil)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let rewards = try decoder.decode(GameRewards.self, from: data)
            guard !rewards.unclaimed.isEmpty else { return 0 }
            let claimBody = try JSONSerialization.data(withJSONObject: ["game_ids": rewards.unclaimed.map { $0.gameId }])
            let claimData = try await AuthService.shared.authorizedData(
                path: "/accounts/children/\(childId)/game-rewards/claim", method: "POST", jsonBody: claimBody)
            let claimed = try decoder.decode(ClaimResponse.self, from: claimData)
            let xp = claimed.claimedXp
            if xp > 0 {
                // Bump the local spendable total (ghar.xp.total is the
                // spendable balance) and push it to the server.
                let defaults = UserDefaults.standard
                let current = defaults.integer(forKey: "ghar.xp.total")
                defaults.set(current + xp, forKey: "ghar.xp.total")
                await SyncEngine.shared.syncNow(childId: childId)
            }
            return xp
        } catch {
            return 0
        }
    }
}
