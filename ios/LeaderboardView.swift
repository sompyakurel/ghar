import SwiftUI
import MessageUI

// MARK: - Quiz stats (streak + totals, tracked on-device)
//
// The leaderboard boards need stats the app didn't track before:
// how many quiz answers were right in a row (best streak) and total
// correct answers. XP and missions were already in UserDefaults.
// These helpers are called from each quiz's answer() — one line each.

enum QuizStats {
    private static let correctKey = "ghar.quiz.correctTotal"
    private static let bestKey = "ghar.quiz.streakBest"
    private static let currentKey = "ghar.quiz.currentStreak"
    private static let defaults = UserDefaults.standard

    static var correctTotal: Int { defaults.integer(forKey: correctKey) }
    static var streakBest: Int { defaults.integer(forKey: bestKey) }

    /// Call on every correct quiz answer.
    static func recordCorrect() {
        defaults.set(correctTotal + 1, forKey: correctKey)
        let run = defaults.integer(forKey: currentKey) + 1
        defaults.set(run, forKey: currentKey)
        if run > streakBest { defaults.set(run, forKey: bestKey) }
        LeaderboardSync.shared.syncSoon()
        // Quiz milestone stickers grant the moment a threshold is
        // crossed (50/100/250/500 lifetime correct) — with a fanfare.
        if QuizStickers.check() { WinFanfare.play() }
    }

    /// Call on every wrong quiz tap — the streak resets.
    static func recordWrong() {
        defaults.set(0, forKey: currentKey)
    }
}

// MARK: - Shaky Words (quiz misses, persisted on-device)
//
// The words the quiz catches, so they can be practised back out.
// Same shape as the website's `ghar.quiz.missed` (word id -> miss
// count, JSON in UserDefaults): a first wrong try on a card records
// a miss; a clean first-try solve pays one miss back off. The
// Shaky Words practice deck reads this (most-missed first).
// Local-only, like the website — it is not one of the synced tables.
enum QuizMissed {
    struct Entry: Codable, Equatable {
        var misses: Int
        var updatedAt: Double
    }

    private static let key = "ghar.quiz.missed"
    private static let metaKey = "ghar.quiz.missedMeta"
    private static let defaults = UserDefaults.standard

    static var all: [String: Int] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: Int].self, from: data)
        else { return [:] }
        return decoded.filter { $0.value > 0 }
    }

    /// Full per-word shaky state including timestamps and zero-miss tombstones
    /// for bidirectional sync between website and iOS app.
    static var entries: [String: Entry] {
        var map: [String: Entry] = {
            guard let data = defaults.data(forKey: metaKey),
                  let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
            else { return [:] }
            return decoded
        }()
        // Migrate any legacy `ghar.quiz.missed` entries that predate timestamps.
        for (id, count) in all where map[id] == nil {
            map[id] = Entry(misses: count, updatedAt: 1)
        }
        return map
    }

    private static func saveEntries(_ map: [String: Entry]) {
        if let metaData = try? JSONEncoder().encode(map) {
            defaults.set(metaData, forKey: metaKey)
        }
        let active = map.compactMapValues { $0.misses > 0 ? $0.misses : nil }
        if let data = try? JSONEncoder().encode(active) {
            defaults.set(data, forKey: key)
        }
    }

    /// Replace local shaky-word state with the server-merged map.
    static func applyMerged(_ merged: [String: Entry]) {
        saveEntries(merged)
    }

    /// A card solved after a wrong try — one more miss for this word.
    static func noteMiss(_ id: String) {
        var map = entries
        let cur = map[id]?.misses ?? 0
        map[id] = Entry(misses: cur + 1, updatedAt: Date().timeIntervalSince1970)
        saveEntries(map)
    }

    /// A clean first-try solve — one miss paid back off. At zero the
    /// word leaves the shaky list (stored as a 0-miss tombstone for sync).
    static func noteMastered(_ id: String) {
        var map = entries
        guard let cur = map[id], cur.misses > 0 else { return }
        map[id] = Entry(misses: max(cur.misses - 1, 0), updatedAt: Date().timeIntervalSince1970)
        saveEntries(map)
    }

    /// Removes a word completely from the shaky list once proven clean
    /// inside Shaky Words mastery practice.
    static func clear(_ id: String) {
        var map = entries
        guard let cur = map[id], cur.misses > 0 else { return }
        map[id] = Entry(misses: 0, updatedAt: Date().timeIntervalSince1970)
        saveEntries(map)
    }
}

// MARK: - Leaderboard networking

/// One player row from GET /leaderboard/{code}.
struct LeaderboardPlayer: Codable, Identifiable {
    var id: String { nickname }
    let nickname: String
    let xp: Int
    let dayStreak: Int
    let quizStreakBest: Int
    let quizCorrectTotal: Int
    let missionsDone: Int
    /// Stickers this player received in the last 7 days, {sticker: count}.
    /// `var` so a sent sticker can bump the count optimistically.
    var reactions: [String: Int]
    /// Weekly league (Phase 5.2): tier + XP earned this week.
    /// Absent on older servers — the badge just doesn't show.
    let league: LeagueInfo?

    private enum CodingKeys: String, CodingKey {
        case nickname, xp
        case dayStreak = "day_streak"
        case quizStreakBest = "quiz_streak_best"
        case quizCorrectTotal = "quiz_correct_total"
        case missionsDone = "missions_done"
        case reactions
        case league
    }

    // day_streak is new (2026-12-02) — older servers don't send it.
    // Default to 0 so the board still loads against them.
    // reactions is new in 1.1 the same way — absent means none yet.
    // league is new in 1.1 the same way — absent means no badge.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nickname = try c.decode(String.self, forKey: .nickname)
        xp = try c.decode(Int.self, forKey: .xp)
        dayStreak = try c.decodeIfPresent(Int.self, forKey: .dayStreak) ?? 0
        quizStreakBest = try c.decode(Int.self, forKey: .quizStreakBest)
        quizCorrectTotal = try c.decode(Int.self, forKey: .quizCorrectTotal)
        missionsDone = try c.decode(Int.self, forKey: .missionsDone)
        reactions = try c.decodeIfPresent([String: Int].self, forKey: .reactions) ?? [:]
        league = try c.decodeIfPresent(LeagueInfo.self, forKey: .league)
    }
}

/// Weekly league (Phase 5.2): Kansa (Bronze) -> Chandi (Silver) ->
/// Sun (Gold) -> Hira (Diamond). Everyone starts in Kansa; the week
/// settles every Monday — top finisher climbs one, bottom drops one
/// (nobody drops for losing a two-player week). The server sends this
/// per player on the board; the app only displays it.
struct LeagueInfo: Codable {
    let tier: String
    let tierIndex: Int
    let weekXP: Int

    private enum CodingKeys: String, CodingKey {
        case tier
        case tierIndex = "tier_index"
        case weekXP = "week_xp"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tier = try c.decodeIfPresent(String.self, forKey: .tier) ?? ""
        tierIndex = try c.decodeIfPresent(Int.self, forKey: .tierIndex) ?? 0
        weekXP = try c.decodeIfPresent(Int.self, forKey: .weekXP) ?? 0
    }
}

/// League icons + labels, mirroring the website exactly — the label
/// always carries the English tier in parentheses (standing rule).
private let LEAGUE_ICONS = ["Kansa": "🥉", "Chandi": "🥈", "Sun": "🥇", "Hira": "💎"]
private let LEAGUE_LABELS = [
    "Kansa": "Kansa (Bronze)",
    "Chandi": "Chandi (Silver)",
    "Sun": "Sun (Gold)",
    "Hira": "Hira (Diamond)",
]

/// Reaction stickers (Phase 5.1): the fixed positive-only set, mirroring
/// the server allowlist exactly — no free text, nothing negative.
/// A signed-in learner may send 5 a day (Eastern) to board-mates.
private let STICKERS = ["बबाल!", "शाबाश!", "खत्रा!", "👏", "🔥"]

private struct ReactionResponse: Decodable {
    let ok: Bool
    let remaining: Int?
}

private struct GroupResponse: Decodable { let code: String; let name: String? }
/// NOTE: intentionally NOT private. fetchRankings is an internal
/// function and returns this type — a private return type makes the
/// compiler demand the function be fileprivate (Xcode error,
/// 2026-12-06). Internal here is fine; it's only used in this file.
struct RankingsResponse: Decodable {
    let code: String
    let name: String?
    let players: [LeaderboardPlayer]
    /// Kick feature (2026-12-05): the group leader's nickname, the
    /// co-leaders' nicknames, and whether the caller is the owner /
    /// a co-leader / kicked. All optional — older servers don't send
    /// them and the board just shows no badges.
    let ownerNickname: String?
    let adminNicknames: [String]?
    let isOwner: Bool?
    let isAdmin: Bool?
    let kicked: Bool?
    /// Claim (2026-12-05): false when the group has no owner yet
    /// (created from the app before the owner was recorded) — the
    /// board shows a Claim ownership button then.
    let hasOwner: Bool?

    private enum CodingKeys: String, CodingKey {
        case code, name, players
        case ownerNickname = "owner_nickname"
        case hasOwner = "has_owner"
        case adminNicknames = "admin_nicknames"
        case isOwner = "is_owner"
        case isAdmin = "is_admin"
        case kicked
    }
}

enum LeaderboardAPI {
    static let base = "https://backend-patient-wave-3724.fly.dev"

    static func createGroup(name: String) async throws -> (code: String, name: String?) {
        var req = URLRequest(url: URL(string: base + "/leaderboard/group")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Signed in: send the token so the server records this parent
        // as the group's owner (kick feature, 2026-12-05). Without it
        // the group is ownerless and nobody can kick or promote.
        if let token = KeychainStore.loadSessionToken() {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        // Crown fix (2026-12-06): send the active learner's id so the
        // server records WHICH child created the group. The owner is a
        // parent, but a parent can have several children in one group —
        // without the creator child, the crown resolved from the first
        // scores row with that parent_id and landed on a sibling (baht)
        // instead of the creator.
        var body: [String: Any] = ["name": name]
        if let childId = UserDefaults.standard.string(forKey: "ghar.account.childId"), !childId.isEmpty {
            body["child_id"] = childId
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: req)
        let resp = try JSONDecoder().decode(GroupResponse.self, from: data)
        return (resp.code, resp.name)
    }

    /// Percent-encode a single path segment (group code) so spaces,
    /// emojis, or `#`/`%`/`/` never produce a nil URL or crash.
    private static func encodedPathSegment(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return nil }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return trimmed.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    private static func encodedQueryValue(_ raw: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    static func joinCheck(code: String) async throws -> Bool {
        guard let seg = encodedPathSegment(code),
              let url = URL(string: base + "/leaderboard/\(seg)") else {
            return false
        }
        let (_, resp) = try await URLSession.shared.data(from: url)
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    static func fetchRankings(code: String) async throws -> RankingsResponse {
        guard let seg = encodedPathSegment(code),
              let url = URL(string: base + "/leaderboard/\(seg)") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url)
        // Signed in: the server hides nicknames this parent blocked.
        // Anonymous readers see the whole board.
        if let token = KeychainStore.loadSessionToken() {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(RankingsResponse.self, from: data)
    }

    static func submitScore(groupCode: String, nickname: String) async {
        let d = UserDefaults.standard
        let completed: Set<String> =
            ((try? JSONDecoder().decode(Set<String>.self,
                from: d.data(forKey: "ghar.missions.completed") ?? Data())) ?? [])
            .union((try? JSONDecoder().decode(Set<String>.self,
                from: d.data(forKey: "ghar.missions.verified") ?? Data())) ?? [])
        let body: [String: Any] = [
            "group_code": groupCode,
            "nickname": nickname,
            "xp": d.integer(forKey: "ghar.xp.total"),
            "quiz_streak_best": QuizStats.streakBest,
            "quiz_correct_total": QuizStats.correctTotal,
            "missions_done": completed.count,
            "day_streak": Streak.activeCount,
        ]
        var req = URLRequest(url: URL(string: base + "/leaderboard/score")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Signed in: send the token so the server recognises this parent.
        // Without it the post is anonymous, and a row the website already
        // claimed with a token rejects it (409 "Nickname already taken")
        // — which is why the app's scores, including day_streak, never
        // landed for rej. Signed out, the post stays anonymous as before.
        if let token = KeychainStore.loadSessionToken() {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        // Fire and forget — a missed sync just retries next time.
        _ = try? await URLSession.shared.data(for: req)
    }

    static func deleteScore(groupCode: String, nickname: String) async throws {
        guard let seg = encodedPathSegment(groupCode),
              var components = URLComponents(string: base + "/leaderboard/\(seg)/score") else {
            throw URLError(.badURL)
        }
        components.queryItems = [URLQueryItem(name: "nickname", value: nickname)]
        guard let url = components.url else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        if let token = KeychainStore.loadSessionToken() {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (_, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
    }

    /// Block a nickname in this group (parent session required). The
    /// server hides that player's row for this parent on every device.
    static func blockNickname(groupCode: String, nickname: String) async throws {
        guard let seg = encodedPathSegment(groupCode) else { throw URLError(.badURL) }
        let body = try JSONSerialization.data(withJSONObject: ["nickname": nickname])
        _ = try await AuthService.shared.authorizedData(
            path: "/leaderboard/\(seg)/block",
            method: "POST", jsonBody: body)
    }

    /// Undo a block (parent session required).
    static func unblockNickname(groupCode: String, nickname: String) async throws {
        guard let seg = encodedPathSegment(groupCode) else { throw URLError(.badURL) }
        let encoded = encodedQueryValue(nickname)
        _ = try await AuthService.shared.authorizedData(
            path: "/leaderboard/\(seg)/block?nickname=\(encoded)",
            method: "DELETE", jsonBody: nil)
    }

    /// Kick a member out of the group (group leader / co-leader only).
    /// The server deletes their scores and blocks them rejoining.
    static func kickMember(groupCode: String, nickname: String) async throws {
        guard let seg = encodedPathSegment(groupCode) else { throw URLError(.badURL) }
        let encoded = encodedQueryValue(nickname)
        _ = try await AuthService.shared.authorizedData(
            path: "/leaderboard/\(seg)/member?nickname=\(encoded)",
            method: "DELETE", jsonBody: nil)
    }

    /// Make a member a co-leader (group leader only).
    static func promoteAdmin(groupCode: String, nickname: String) async throws {
        guard let seg = encodedPathSegment(groupCode) else { throw URLError(.badURL) }
        let body = try JSONSerialization.data(withJSONObject: ["nickname": nickname])
        _ = try await AuthService.shared.authorizedData(
            path: "/leaderboard/\(seg)/admins",
            method: "POST", jsonBody: body)
    }

    /// Remove a co-leader (group leader only). They stay in the group
    /// as a regular member — this only strips the role.
    static func demoteAdmin(groupCode: String, nickname: String) async throws {
        guard let seg = encodedPathSegment(groupCode) else { throw URLError(.badURL) }
        let encoded = encodedQueryValue(nickname)
        _ = try await AuthService.shared.authorizedData(
            path: "/leaderboard/\(seg)/admins?nickname=\(encoded)",
            method: "DELETE", jsonBody: nil)
    }

    /// Claim ownership of an ownerless group (2026-12-05). Only a
    /// member may claim, and only while the group has no leader —
    /// first come, first served. For groups created from the app
    /// before the owner was recorded (Bhatmas, TIGER-44).
    static func claimOwnership(groupCode: String) async throws {
        guard let seg = encodedPathSegment(groupCode) else { throw URLError(.badURL) }
        _ = try await AuthService.shared.authorizedData(
            path: "/leaderboard/\(seg)/claim",
            method: "POST", jsonBody: nil)
    }

    /// Send a reaction sticker to a board-mate (Phase 5.1, parent
    /// session required). The sender is the active child; the server
    /// caps it at 5 per child per Eastern day and rejects sends to
    /// yourself, to a player off your board, or a sticker outside the
    /// allowlist. Returns the remaining sends today. Throws AuthError
    /// carrying the server's own detail (422/429/404/401) so the view
    /// can show it in the player's own words.
    static func sendReaction(childId: String, toNickname: String, sticker: String) async throws -> Int {
        let body = try JSONSerialization.data(withJSONObject: [
            "child_id": childId,
            "to_nickname": toNickname,
            "sticker": sticker,
        ])
        let data = try await AuthService.shared.authorizedData(
            path: "/leaderboard/reactions", method: "POST", jsonBody: body)
        let resp = try JSONDecoder().decode(ReactionResponse.self, from: data)
        return resp.remaining ?? 0
    }

    /// Save this child's leaderboard identity on the server (group code,
    /// nickname, group name) so it survives on other devices. Best
    /// effort — the sync engine retries it on the next sync.
    static func saveIdentity(groupCode: String, nickname: String, groupName: String) {
        // A stored session token means a parent is signed in.
        // KeychainStore is NOT MainActor-isolated, so this check works
        // from a plain static function — AuthService.shared is
        // MainActor-isolated (Swift 6) and can't be touched here.
        // The POST itself runs in a MainActor Task, which can.
        guard let _ = KeychainStore.loadSessionToken(),
              let childId = UserDefaults.standard.string(forKey: "ghar.account.childId"),
              !childId.isEmpty else { return }
        let body: [String: Any] = ["group_code": groupCode, "nickname": nickname, "group_name": groupName]
        let data = try? JSONSerialization.data(withJSONObject: body)
        Task { @MainActor in
            _ = try? await AuthService.shared.authorizedData(
                path: "/accounts/children/\(childId)/leaderboard-identity",
                method: "POST", jsonBody: data)
        }
    }

    /// Remove this child's leaderboard identity from the server (leave).
    static func deleteIdentity() {
        guard let _ = KeychainStore.loadSessionToken(),
              let childId = UserDefaults.standard.string(forKey: "ghar.account.childId"),
              !childId.isEmpty else { return }
        Task { @MainActor in
            _ = try? await AuthService.shared.authorizedData(
                path: "/accounts/children/\(childId)/leaderboard-identity",
                method: "DELETE", jsonBody: nil)
        }
    }
}

// MARK: - Sync coordinator

/// Debounced background sync. Quiz answers call syncSoon(); the actual
/// POST happens at most once every 10s so rapid-fire quizzes don't spam.
final class LeaderboardSync: ObservableObject {
    static let shared = LeaderboardSync()
    private var lastSync = Date.distantPast
    private var pending = false

    private init() {}

    func syncSoon() {
        guard let code = UserDefaults.standard.string(forKey: "ghar.leaderboard.groupCode"),
              let name = UserDefaults.standard.string(forKey: "ghar.leaderboard.nickname"),
              !code.isEmpty, !name.isEmpty else { return }
        let now = Date()
        if now.timeIntervalSince(lastSync) < 10 {
            // Too soon — mark pending so the next window picks it up.
            if !pending {
                pending = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                    self?.pending = false
                    self?.syncSoon()
                }
            }
            return
        }
        lastSync = now
        Task { await LeaderboardAPI.submitScore(groupCode: code, nickname: name) }
    }

    /// Immediate, awaited score post. Board refresh uses this instead
    /// of syncSoon(): the debounced fire-and-forget post raced the
    /// rankings fetch, so a just-earned streak/XP could still show
    /// the old board row.
    func syncNow() async {
        guard let code = UserDefaults.standard.string(forKey: "ghar.leaderboard.groupCode"),
              let name = UserDefaults.standard.string(forKey: "ghar.leaderboard.nickname"),
              !code.isEmpty, !name.isEmpty else { return }
        lastSync = Date()
        pending = false
        await LeaderboardAPI.submitScore(groupCode: code, nickname: name)
    }
}

// MARK: - Leaderboard view (the 🏆 tab)

struct LeaderboardView: View {
    /// The content pack, for the friend-games hub (Memory Match and
    /// Word Scramble duels look words up by id). Nil is fine — the
    /// duel views show a "couldn't load" note instead.
    let pack: ContentPack?
    /// Deep-link into the Friend Games hub, driven by ContentView when
    /// the parent taps a duel-game notification. Bound to the
    /// NavigationLink below so the tap pushes the hub from anywhere in
    /// the app; it flips back off when the parent navigates back.
    @Binding var showFriendGames: Bool

    @AppStorage("ghar.leaderboard.groupCode") private var groupCode = ""
    @AppStorage("ghar.leaderboard.nickname") private var nickname = ""
    @AppStorage("ghar.leaderboard.groupName") private var groupName = ""
    /// Which learner the local identity belongs to (the sync engine
    /// reads this so a second child's board doesn't inherit the first's).
    @AppStorage("ghar.leaderboard.childId") private var identityChildId = ""
    /// Premium unlock, for the Games section gates (same key the
    /// Quiz tab reads — PremiumManager keeps it in sync).
    @AppStorage("ghar.premium.unlocked") private var isUnlocked = false
    /// The Games section starts collapsed so the board stays the
    /// first thing on the page; tap to open it.
    @State private var gamesExpanded = false

    @State private var players: [LeaderboardPlayer] = []
    /// Kick feature (2026-12-05): the group leader's nickname, the
    /// co-leaders' nicknames, and whether this parent is the owner /
    /// a co-leader. Drives the badges and the kick/promote menu.
    @State private var ownerNickname: String? = nil
    @State private var adminNicknames: [String] = []
    @State private var isOwner = false
    @State private var isAdmin = false
    /// Claim (2026-12-05): false while the group has no leader yet.
    @State private var hasOwner = true
    @State private var showingClaimConfirm = false
    @State private var showingKickedAlert = false
    @State private var kickError: String? = nil
    @State private var selectedBoard = 0
    @State private var loading = false
    @State private var error: String?
    @State private var staleNotice = false

    // Join/create form state
    @State private var setupStep = 1 // 1 = nickname, 2 = create or join
    private enum SetupField { case nickname, groupName, code }
    @FocusState private var focusedField: SetupField?
    @State private var nameInput = ""
    @State private var confirmedName = ""
    @State private var groupNameInput = ""
    @State private var codeInput = ""
    @State private var busy = false
    @State private var joinError: String?
    @State private var showingDeleteConfirm = false
    @State private var deleteError: String?
    @State private var showingLeaveConfirm = false
    @State private var showingShareCode = false
    @State private var codeCopied = false

    // Report / block (Phase 4): a reported or blocked nickname is
    // hidden for this parent immediately (stored as "CODE:nickname"
    // so the same name in another group is untouched). A report also
    // emails Som — he works the queue, and his decision applies to
    // everyone within 24 hours.
    @State private var blockedNicknames: Set<String> = []
    @State private var reportedNicknames: Set<String> = []
    @State private var reportingPlayer: LeaderboardPlayer?
    @State private var pendingReportPlayer: LeaderboardPlayer?
    @State private var reportReason = ""
    @State private var showingMailComposer = false
    @State private var reportMailSubject = ""
    @State private var reportMailBody = ""
    @State private var showingBlockedSheet = false

    // Reaction stickers (Phase 5.1): which player's sticker picker is
    // open (nil = none), and the last send failure to show inline.
    // `sendingSticker` is the single-shot guard: one tap sends one
    // sticker, and no second tap can start while one is in flight.
    @State private var reactingTo: String?
    @State private var reactError: String?
    /// Which player's row a send error belongs to. The picker closes
    /// the instant a sticker is tapped (reactingTo = nil), so the
    /// error can't be gated on reactingTo — it would never show.
    /// (2026-12-03: a failed send showed nothing at all, so Som saw
    /// only the old बबाल! and had no idea why the new sticker didn't
    /// land.)
    @State private var reactErrorPlayer: String?
    @State private var sendingSticker = false

    // Grown-ups gate (build 16): leaderboard setup sits behind the same
    // press-and-hold gate idea as the purchase gate — a grown-up sets up
    // a group, so a child tapping around can't create or join one alone.
    @State private var gatePassed = false
    @State private var gateProgress = 0.0
    @State private var gateTimer: Timer?

    private let boards = ["⭐ XP", "🔥 Streak", "🎯 Quiz Streak", "✅ Correct", "🚩 Missions"]

    var body: some View {
        Group {
            if groupCode.isEmpty || nickname.isEmpty {
                setupView
            } else {
                rankingsView
            }
        }
        .navigationTitle("Leaderboard")
        // Hosted on the outer Group so they survive rankingsView <-> setupView
        // swaps: the kicked alert, the Friend Games deep link (push tap or home
        // banner before a group identity has loaded), and the empty-identity
        // auto-sync that rankingsView's own .task could never run.
        .alert("You've been removed from this group", isPresented: $showingKickedAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("The group leader or a co-leader removed you. You can join a different group with a new code.")
        }
        .navigationDestination(isPresented: $showFriendGames) {
            FriendGamesView(pack: pack)
        }
        .task {
            if groupCode.isEmpty || nickname.isEmpty {
                await SyncEngine.shared.syncNow()
                let syncedCode = UserDefaults.standard.string(forKey: "ghar.leaderboard.groupCode") ?? ""
                let syncedNick = UserDefaults.standard.string(forKey: "ghar.leaderboard.nickname") ?? ""
                let syncedName = UserDefaults.standard.string(forKey: "ghar.leaderboard.groupName") ?? ""
                if !syncedCode.isEmpty && !syncedNick.isEmpty {
                    groupCode = syncedCode
                    nickname = syncedNick
                    groupName = syncedName
                }
            }
        }
    }

    // MARK: Setup (two steps: nickname first, then create or join)

    private var setupView: some View {
        ScrollView {
            VStack(spacing: 20) {
                Text("🏆").font(.system(size: 64))
                Text("Family Leaderboard")
                    .font(.title2).bold()
                Text("Family & friends. May the best Nepali win.\nNo accounts — just a nickname and a group code.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .font(.subheadline)

                if !gatePassed {
                    gateSection
                } else if setupStep == 1 {
                    TextField("Pick a fun nickname — not your real name", text: $nameInput)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .nickname)
                        .padding(.horizontal)

                    Button("Continue →") {
                        // Server caps nicknames at 20 chars — cap here too,
                        // or a longer name silently never syncs (audit fix).
                        confirmedName = String(nameInput.trimmingCharacters(in: .whitespaces).prefix(20))
                        joinError = nil
                        setupStep = 2
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(nameInput.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                } else {
                    Text("Hey, \(confirmedName)! 👋")
                        .font(.headline)

                    TextField("Name your group (e.g. Tiger Family)", text: $groupNameInput)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .groupName)
                        .padding(.horizontal)

                    Button("Create a new group") {
                        Task { await createGroup() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)

                    Text("You'll get a code like TIGER-42 to share with family & friends.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Divider().padding(.horizontal)

                    Text("…or join with a code").font(.subheadline).foregroundStyle(.secondary)
                    TextField("Code (like TIGER-42)", text: $codeInput)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                        .focused($focusedField, equals: .code)
                        .padding(.horizontal)

                    Button("Join group") {
                        Task { await joinGroup() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(codeInput.trimmingCharacters(in: .whitespaces).isEmpty || busy)

                    Button("← Change nickname") {
                        setupStep = 1
                        joinError = nil
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                if busy { ProgressView() }
                if let joinError {
                    Text(joinError).foregroundStyle(.red).font(.subheadline)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .onAppear {
            focusedField = (setupStep == 1 ? .nickname : .groupName)
        }
        .onChange(of: setupStep) { _, newStep in
            focusedField = (newStep == 1 ? .nickname : .groupName)
        }
    }

    // MARK: Grown-ups gate section (shown before nickname / group setup)

    private var gateSection: some View {
        VStack(spacing: 20) {
            Text("Grown-ups only")
                .font(.title3).bold()
            Text("Only a grown-up should set up the family leaderboard. Press and hold the button below until it fills up.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .font(.subheadline)
                .padding(.horizontal)

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 18)
                    .fill(Color(.systemGroupedBackground))
                GeometryReader { geo in
                    RoundedRectangle(cornerRadius: 18)
                        .fill(Color.accentColor)
                        .frame(width: geo.size.width * max(0, min(1, gateProgress)))
                }
                Text(gateProgress >= 1 ? "✓" : "Hold to continue")
                    .bold()
                    .frame(maxWidth: .infinity)
            }
            .frame(height: 60)
            .padding(.horizontal, 32)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in startGateHold() }
                    .onEnded { _ in cancelGateHold() }
            )
            .accessibilityLabel("Press and hold to confirm you are a grown-up")

            Text("Nicknames are only shared inside your private group.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .onDisappear { gateTimer?.invalidate() }
    }

    private func startGateHold() {
        guard gateTimer == nil, gateProgress < 1 else { return }
        gateTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
            DispatchQueue.main.async {
                gateProgress += 0.05 / 2.5
                if gateProgress >= 1 {
                    timer.invalidate()
                    gateTimer = nil
                    gatePassed = true
                }
            }
        }
    }

    private func cancelGateHold() {
        gateTimer?.invalidate()
        gateTimer = nil
        if gateProgress < 1 { gateProgress = 0 }
    }

    private func createGroup() async {
        busy = true; joinError = nil
        defer { busy = false }
        do {
            let (code, name) = try await LeaderboardAPI.createGroup(name: groupNameInput.trimmingCharacters(in: .whitespaces))
            nickname = confirmedName
            groupCode = code
            groupName = name ?? ""
            identityChildId = UserDefaults.standard.string(forKey: "ghar.account.childId") ?? ""
            LeaderboardAPI.saveIdentity(groupCode: code, nickname: confirmedName, groupName: name ?? "")
            LeaderboardSync.shared.syncSoon()
            showingShareCode = true
            await refresh()
        } catch {
            joinError = "Couldn't create a group. Check your connection."
        }
    }

    private func joinGroup() async {
        busy = true; joinError = nil
        defer { busy = false }
        let code = codeInput.trimmingCharacters(in: .whitespaces).uppercased()
        do {
            guard try await LeaderboardAPI.joinCheck(code: code) else {
                joinError = "That code doesn't exist. Check it and try again."
                return
            }
            // Nickname must be unique in the group — no silent overwrites.
            let resp = try await LeaderboardAPI.fetchRankings(code: code)
            let players = resp.players
            let fetchedName = resp.name
            if players.contains(where: { $0.nickname.lowercased() == confirmedName.lowercased() }) {
                joinError = "\"\(confirmedName)\" is already taken in this group — pick another nickname."
                setupStep = 1
                return
            }
            nickname = confirmedName
            groupCode = code
            groupName = fetchedName ?? ""
            identityChildId = UserDefaults.standard.string(forKey: "ghar.account.childId") ?? ""
            LeaderboardAPI.saveIdentity(groupCode: code, nickname: confirmedName, groupName: fetchedName ?? "")
            LeaderboardSync.shared.syncSoon()
            await refresh()
        } catch {
            joinError = "Couldn't reach the leaderboard. Check your connection."
        }
    }

    // MARK: Games (collapsible section on the leaderboard)

    /// The word pool for solo games — the same rule as the Quiz tab:
    /// Premium plays every deck, a free account plays the free
    /// decks (Alphabets + Numbers) only.
    private var soloWords: [Word] {
        guard let pack else { return [] }
        if isUnlocked {
            return pack.decks.flatMap { $0.words }
        }
        return pack.decks.filter { $0.id == "alphabet" || $0.id == "numbers" }.flatMap { $0.words }
    }

    /// Every game in one place: solo play and local 2-player live
    /// here. Online duels stay under "Play with friends" above.
    /// The five game cards that lived on the Quiz tab moved here
    /// (Balloon Pop, Bagh-Chal, Chess, Memory Match, Word Scramble),
    /// plus Quiz Blitz and Places Quiz, so all seven games are in
    /// this one section. Premium gates match the solo rules: only
    /// Balloon Pop is free on the free tier (Som, 2026-11-11);
    /// Quiz Blitz and Places Quiz carry their own free-question
    /// limits inside the game itself.
    private var gamesSection: some View {
        DisclosureGroup(isExpanded: $gamesExpanded) {
            VStack(spacing: 8) {
                gameRow(icon: "🎈", title: "Balloon Pop",
                        subtitle: "Hear the word, pop its balloon! · 60s rounds",
                        locked: false) {
                    BalloonPopView(words: soloWords)
                }
                gameRow(icon: "🐯", title: "Bagh-Chal",
                        subtitle: "Trap the tigers with your goats! · 2 Players too",
                        locked: !isUnlocked) {
                    if isUnlocked { BaghChalView() } else { PaywallView() }
                }
                gameRow(icon: "♟️", title: "Chess",
                        subtitle: "Vs computer or 2 Players · pick a board theme",
                        locked: !isUnlocked) {
                    if isUnlocked { ChessSoloView(pack: pack) } else { PaywallView() }
                }
                gameRow(icon: "🧠", title: "Memory Match",
                        subtitle: "Match the picture to its word",
                        locked: !isUnlocked) {
                    if isUnlocked {
                        if let pack {
                            MemoryMatchSoloView(pack: pack)
                        } else {
                            Text("The word pack didn't load — try again.").padding()
                        }
                    } else { PaywallView() }
                }
                gameRow(icon: "🔤", title: "Word Scramble",
                        subtitle: "Unscramble six words · +5 XP clean per word",
                        locked: !isUnlocked) {
                    if isUnlocked {
                        if let pack {
                            WordScrambleSoloView(pack: pack)
                        } else {
                            Text("The word pack didn't load — try again.").padding()
                        }
                    } else { PaywallView() }
                }
                gameRow(icon: "⚡", title: "Quiz Blitz",
                        subtitle: "Quick-fire quiz · 5 free questions",
                        locked: false) {
                    QuizFeedView(words: soloWords, blitzMode: true)
                }
                gameRow(icon: "🗺️", title: "Places Quiz",
                        subtitle: "Where is this place? · 4 free questions",
                        locked: false) {
                    PlacesQuizView()
                }
            }
            .padding(.top, 8)
        } label: {
            HStack {
                Text("🎮 Games")
                    .font(.headline)
                Spacer()
                Text("Solo & 2-player")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(Color.accentColor.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }

    /// One game row in the Games section: icon + name + subtitle,
    /// a lock when Premium is needed, and a chevron. The destination
    /// is the solo game (or the paywall when locked).
    private func gameRow<Destination: View>(icon: String, title: String, subtitle: String, locked: Bool, @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 12) {
                Text(icon).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if locked {
                    Text("🔒").font(.caption)
                }
                Image(systemName: "chevron.right")
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
        }
        .buttonStyle(.plain)
    }

    // MARK: Rankings

    private var rankingsView: some View {
        VStack(spacing: 0) {
            // Board tabs (2026-12-03): explicit tappable chips instead
            // of a segmented Picker — bigger tap targets, and the
            // selected board is unmistakable (highlighted orange), so
            // a tap always shows it landed even when the board below
            // is empty and has nothing to re-sort. The segmented
            // Picker looked fine in code but Som couldn't get a tap
            // to land on Streak / Quiz Streak. Chips are subheadline
            // size and wrap to two lines (adaptive grid), since five
            // don't fit on one row at this size.
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 8)], spacing: 8) {
                ForEach(boards.indices, id: \.self) { i in
                    Button(boards[i]) {
                        selectedBoard = i
                    }
                    .font(.subheadline)
                    .fontWeight(selectedBoard == i ? .bold : .regular)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity)
                    .background(selectedBoard == i ? Color.orange : Color(.secondarySystemBackground))
                    .foregroundStyle(selectedBoard == i ? .white : .primary)
                    .clipShape(Capsule())
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)

            // Friend games: challenge a group-mate to chess, Bagh-Chal
            // or a duel. The hub lives here, on the leaderboard page,
            // like the website's friends.js renderHub. Driven via
            // navigationDestination(isPresented:) so a tapped duel
            // notification can push the hub from anywhere, not only
            // when the parent taps this row by hand.
            Button {
                showFriendGames = true
            } label: {
                HStack {
                    Text("🎮 Play with friends")
                        .font(.headline)
                    Spacer()
                    Text("All 7 games")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.secondary)
                }
                .padding()
                .background(Color.accentColor.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .padding(.horizontal)
            // Games: solo + local 2-player, all seven in one
            // collapsible section. Duels stay in Play with friends.
            gamesSection

            if loading && players.isEmpty {
                Spacer(); ProgressView(); Spacer()
            } else if let error {
                Spacer()
                Text(error).foregroundStyle(.secondary)
                Button("Try again") { Task { await refresh() } }
                    .buttonStyle(.bordered)
                Spacer()
            } else if players.isEmpty {
                Spacer()
                Text("Nobody's on the board yet.\nPlay a quiz — your score will show up here.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                if staleNotice {
                    Text("Couldn't reach the server — showing your last saved board.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                }
                List(sortedPlayers.enumerated().map { $0 }, id: \.element.id) { index, player in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(medal(for: index)).font(.title2)
                            Text(player.nickname).font(.headline)
                            // Kick feature (2026-12-05): crown for the
                            // group leader, shield for co-leaders.
                            if isGroupOwner(player) {
                                Text("👑").font(.caption)
                                    .accessibilityLabel("Group leader")
                            } else if isCoLeader(player) {
                                Text("🛡️").font(.caption)
                                    .accessibilityLabel("Co-leader")
                            }
                            if player.nickname == nickname {
                                Text("you")
                                    .font(.caption).bold()
                                    .padding(.horizontal, 8).padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.15))
                                    .clipShape(Capsule())
                            }
                            Spacer()
                            Text(scoreText(for: player))
                                .font(.headline).monospacedDigit()
                        }
                        // Weekly league: tier + this week's XP (settles
                        // every Monday). Same line as the website.
                        if let lg = player.league, !lg.tier.isEmpty {
                            Text("\(LEAGUE_ICONS[lg.tier] ?? "") \(LEAGUE_LABELS[lg.tier] ?? lg.tier) league · \(lg.weekXP) XP this week")
                                .font(.caption)
                                .fontWeight(.bold)
                                .foregroundStyle(.secondary)
                        }
                        // Stickers this player received in the last 7 days
                        // (server counts), in allowlist order: "🔥 ×2".
                        let chips = STICKERS.filter { (player.reactions[$0] ?? 0) > 0 }
                        if !chips.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(chips, id: \.self) { sticker in
                                    Text("\(sticker) ×\(player.reactions[sticker] ?? 0)")
                                        .font(.caption)
                                        .padding(.horizontal, 8).padding(.vertical, 3)
                                        .background(Color.accentColor.opacity(0.12))
                                        .clipShape(Capsule())
                                }
                            }
                        }
                        // React: signed-in learners cheer a board-mate on.
                        // Never your own row, and guests just see stickers.
                        if canReact(to: player) {
                            Button("🎉 React") {
                                reactError = nil
                                reactErrorPlayer = nil
                                reactingTo = (reactingTo == player.nickname ? nil : player.nickname)
                            }
                            .font(.caption)
                            .buttonStyle(.bordered)
                            if reactingTo == player.nickname {
                                // Sticker picker (2026-12-03, fixed;
                                // 2026-12-06 hardened): the old single-row
                                // HStack of five small buttons overflowed
                                // the row width, so taps landed on the
                                // wrong sticker — everything registered as
                                // बबाल! (the first/leftmost one). Now a
                                // wrapping grid with big, well-separated
                                // buttons. The grid iterates the sticker
                                // STRINGS directly (not indices), so each
                                // button captures its own sticker — no
                                // index to mix up. Matches the website,
                                // which never had this problem.
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 10)], spacing: 10) {
                                    ForEach(STICKERS, id: \.self) { sticker in
                                        Button(sticker) {
                                            reactingTo = nil
                                            Task { await sendSticker(to: player, sticker: sticker) }
                                        }
                                        // borderless (2026-12-06, the real
                                        // reaction bug): inside a List row,
                                        // the default button style let ONE
                                        // tap fire ALL five sticker buttons
                                        // — the console showed all five
                                        // sendSticker calls, and the
                                        // single-shot guard let only the
                                        // first (बबाल!) through. Borderless
                                        // makes each button take its own
                                        // tap, so only the tapped sticker
                                        // sends.
                                        .buttonStyle(.borderless)
                                        .font(.title3)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 10)
                                        .frame(maxWidth: .infinity)
                                        .background(Color.accentColor.opacity(0.1))
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                        .disabled(sendingSticker)
                                    }
                                }
                            }
                            // The error stays on this player's row
                            // after the picker closes, so a failed send
                            // is visible instead of silently showing
                            // the old stickers.
                            if reactErrorPlayer == player.nickname, let reactError {
                                Text(reactError)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                    .listRowBackground(player.nickname == nickname
                        ? Color.accentColor.opacity(0.08) : nil)
                    // Long-press a rival's row to report or block it.
                    // Your own row has no menu (you can't report you).
                    .contextMenu {
                        if player.nickname != nickname {
                            // Leader tools (kick feature, 2026-12-05):
                            // only the group leader or a co-leader can
                            // kick, and only the leader can promote or
                            // demote co-leaders. canKick enforces the
                            // rest (never the leader, never another
                            // co-leader unless you're the owner).
                            if canKick(player) {
                                Button("Kick from group", role: .destructive) {
                                    Task { await kickPlayer(player) }
                                }
                            }
                            if isOwner && !isGroupOwner(player) && !isCoLeader(player) {
                                Button("Make co-leader") {
                                    Task { await promotePlayer(player) }
                                }
                            }
                            if isOwner && isCoLeader(player) {
                                Button("Remove co-leader", role: .destructive) {
                                    Task { await demotePlayer(player) }
                                }
                            }
                            Button("Report") {
                                reportReason = ""
                                pendingReportPlayer = player
                            }
                            Button("Block", role: .destructive) {
                                Task { await blockPlayer(player) }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }

            // Kick / promote errors (kick feature, 2026-12-05) —
            // shown under the board so a failed removal is visible
            // instead of silently doing nothing.
            if let kickError {
                Text(kickError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
            }

            // Claim ownership (2026-12-05): this group was created
            // before the owner was recorded, so it has no leader yet.
            // Only shows while ownerless; claiming makes you the
            // leader (crown, kick + co-leader powers).
            if !hasOwner {
                HStack {
                    Text("This group has no leader yet.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Claim ownership") { showingClaimConfirm = true }
                        .font(.caption)
                }
                .padding(.horizontal)
            }

            // Group code footer with leave + delete-scores buttons
            HStack {
                Text(groupName.isEmpty ? "Group: \(groupCode)" : "\(groupName) · \(groupCode)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !blockedNicknamesInGroup.isEmpty {
                    Button("Blocked (\(blockedNicknamesInGroup.count))") { showingBlockedSheet = true }
                        .font(.caption)
                }
                Button("Delete my scores") { showingDeleteConfirm = true }
                    .font(.caption)
                    .foregroundStyle(.red)
                Button("Leave") { showingLeaveConfirm = true }
                .font(.caption)
            }
            .padding()
            // The dialogs attach to the HStack above — they cannot sit
            // after the `if let deleteError` below (a modifier chained
            // onto an if-statement has no view to infer, and Xcode
            // rejects it with 'Cannot infer contextual base').
            .confirmationDialog("Leave this group?", isPresented: $showingLeaveConfirm, titleVisibility: .visible) {
                Button("Leave group", role: .destructive) {
                    LeaderboardAPI.deleteIdentity()
                    UserDefaults.standard.removeObject(forKey: "ghar.leaderboard.cachedPlayers")
                    groupCode = ""; nickname = ""; groupName = ""; identityChildId = ""; players = []
                    setupStep = 1; nameInput = ""; codeInput = ""; confirmedName = ""
                }
                Button("Stay", role: .cancel) { }
            } message: {
                Text("You'll stop seeing this group's leaderboard. Your scores stay on the board unless you delete them.")
            }
            .confirmationDialog("Delete your scores?", isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
                Button("Delete my scores", role: .destructive) {
                    Task {
                        do {
                            try await LeaderboardAPI.deleteScore(groupCode: groupCode, nickname: nickname)
                            // Only leave the group once the server
                            // confirms the delete (audit R15). A failed
                            // delete used to kick the user out while
                            // their scores stayed on the board.
                            deleteError = nil
                            // Also drop the server identity, or the next sync
                            // silently re-joins the group they just left.
                            LeaderboardAPI.deleteIdentity()
                            UserDefaults.standard.removeObject(forKey: "ghar.leaderboard.cachedPlayers")
                            groupCode = ""; nickname = ""; groupName = ""; identityChildId = ""; players = []
                            setupStep = 1; nameInput = ""; codeInput = ""; confirmedName = ""
                        } catch {
                            deleteError = (error as? AuthError)?.message ?? "Couldn't delete your scores. Check your connection and try again."
                        }
                    }
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This removes your scores from the group forever and leaves the group. This can't be undone.")
            }
            // Kicked (kick feature, 2026-12-05): the leader or a
            // co-leader removed this player — the identity is already
            // cleared, so this just explains why the board is gone.
            // (The kicked alert lives on the outer Group in `body` so it
            // survives the switch from rankingsView to setupView.)
            // Claim ownership (2026-12-05): confirm first — it makes
            // you the leader, with kick + co-leader powers, and only
            // the first member to claim gets it.
            .confirmationDialog("Claim ownership of this group?", isPresented: $showingClaimConfirm, titleVisibility: .visible) {
                Button("Claim ownership") {
                    Task { await claimOwnership() }
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("You'll become the group leader and can remove members and make co-leaders. Only do this if you created the group.")
            }
            // Same rule as the dialogs above: the sheet attaches to
            // the HStack, not after the `if let` below.
            .sheet(isPresented: $showingShareCode) {
                VStack(spacing: 20) {
                    Text("🎉").font(.system(size: 64))
                    Text("Group created!")
                        .font(.title2).bold()
                    Text("Share this code with family & friends so they can join:")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Text(groupCode)
                        .font(.system(size: 40, weight: .bold, design: .monospaced))
                        .padding()
                        .background(Color.accentColor.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 16))

                    Button {
                        UIPasteboard.general.string = groupCode
                        codeCopied = true
                    } label: {
                        Label(codeCopied ? "Copied!" : "Copy code",
                              systemImage: codeCopied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)

                    Button("Done") { showingShareCode = false; codeCopied = false }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
                .presentationDetents([.medium])
            }
            if let deleteError {
                Text(deleteError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
            }
        }
        .task {
            loadHiddenSets()
            loadCachedPlayers()
            // If this device has no leaderboard identity yet, pull the
            // account's (and all progress) now — a signed-in parent should
            // land on their board, not the setup flow. The launch sync can
            // be missed, so the leaderboard syncs itself when it opens
            // without an identity.
            if groupCode.isEmpty || nickname.isEmpty {
                await SyncEngine.shared.syncNow()
                // Adopt the freshly synced identity into this view's state
                // before loading the board (AppStorage refreshes on its
                // own, but this makes the board load in the same pass).
                let syncedCode = UserDefaults.standard.string(forKey: "ghar.leaderboard.groupCode") ?? ""
                let syncedNick = UserDefaults.standard.string(forKey: "ghar.leaderboard.nickname") ?? ""
                let syncedName = UserDefaults.standard.string(forKey: "ghar.leaderboard.groupName") ?? ""
                if !syncedCode.isEmpty && !syncedNick.isEmpty {
                    groupCode = syncedCode
                    nickname = syncedNick
                    groupName = syncedName
                }
            }
            await refresh()
        }
        .refreshable { await refresh() }
        // Report sheet (reason + send) for one player at a time.
        .sheet(item: $pendingReportPlayer) { player in
            ParentalGateView {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    reportingPlayer = player
                }
            }
        }
        .sheet(item: $reportingPlayer) { player in
            reportSheet(for: player)
        }
        // The mail composer, opened once the report sheet has gone
        // away (SwiftUI drops a second sheet presented in the same
        // breath — the 0.5 s pause in sendReport() covers it).
        .sheet(isPresented: $showingMailComposer) {
            MailComposer(to: [Self.reportEmail], subject: reportMailSubject,
                         body: reportMailBody) { showingMailComposer = false }
        }
        // Blocked players for this group, with an Unblock each.
        .sheet(isPresented: $showingBlockedSheet) {
            blockedSheet
        }
    }

    private var sortedPlayers: [LeaderboardPlayer] {
        // Blocked and reported nicknames stay hidden for this parent.
        let visible = players.filter { player in
            !blockedNicknames.contains("\(groupCode):\(player.nickname)") &&
            !reportedNicknames.contains("\(groupCode):\(player.nickname)")
        }
        switch selectedBoard {
        case 1: return visible.sorted { $0.dayStreak > $1.dayStreak }
        case 2: return visible.sorted { $0.quizStreakBest > $1.quizStreakBest }
        case 3: return visible.sorted { $0.quizCorrectTotal > $1.quizCorrectTotal }
        case 4: return visible.sorted { $0.missionsDone > $1.missionsDone }
        default: return visible.sorted { $0.xp > $1.xp }
        }
    }

    private func scoreText(for p: LeaderboardPlayer) -> String {
        switch selectedBoard {
        case 1: return "\(p.dayStreak) day\(p.dayStreak == 1 ? "" : "s")"
        case 2: return "\(p.quizStreakBest) in a row"
        case 3: return "\(p.quizCorrectTotal) right"
        case 4: return "\(p.missionsDone) done"
        default: return "\(p.xp) XP"
        }
    }

    private func medal(for index: Int) -> String {
        switch index {
        case 0: return "🥇"
        case 1: return "🥈"
        case 2: return "🥉"
        default: return "\(index + 1)."
        }
    }

    // MARK: - Report / block helpers

    /// Som's inbox for leaderboard reports — he works the queue
    /// himself, and his decision applies to everyone within 24 hours.
    static let reportEmail = "sompyakurel@gmail.com"

    /// Blocked nicknames in the current group (the stored keys are
    /// "CODE:nickname" so the same name in another group is untouched).
    private var blockedNicknamesInGroup: [String] {
        blockedNicknames
            .filter { $0.hasPrefix("\(groupCode):") }
            .map { String($0.dropFirst(groupCode.count + 1)) }
            .sorted()
    }

    private func loadHiddenSets() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "ghar.leaderboard.blocked"),
           let set = try? JSONDecoder().decode(Set<String>.self, from: data) {
            blockedNicknames = set
        }
        if let data = d.data(forKey: "ghar.leaderboard.reported"),
           let set = try? JSONDecoder().decode(Set<String>.self, from: data) {
            reportedNicknames = set
        }
    }

    private func saveHiddenSets() {
        let d = UserDefaults.standard
        d.set(try? JSONEncoder().encode(blockedNicknames), forKey: "ghar.leaderboard.blocked")
        d.set(try? JSONEncoder().encode(reportedNicknames), forKey: "ghar.leaderboard.reported")
    }

    /// Hide a player right away, then tell the server (it hides the
    /// row for this parent on every device). A failed call still hides
    /// it here; the server filter picks it up once it succeeds.
    private func blockPlayer(_ player: LeaderboardPlayer) async {
        blockedNicknames.insert("\(groupCode):\(player.nickname)")
        saveHiddenSets()
        players.removeAll { $0.nickname == player.nickname }
        try? await LeaderboardAPI.blockNickname(groupCode: groupCode, nickname: player.nickname)
    }

    /// Kick feature (2026-12-05) — role helpers. The leader wears the
    /// crown, co-leaders wear the shield.
    private func isGroupOwner(_ player: LeaderboardPlayer) -> Bool {
        ownerNickname != nil && player.nickname == ownerNickname
    }

    private func isCoLeader(_ player: LeaderboardPlayer) -> Bool {
        adminNicknames.contains(player.nickname)
    }

    /// Who this parent may kick: the leader or a co-leader, anyone but
    /// themselves, never the leader, and a co-leader never another
    /// co-leader (only the owner may remove one).
    private func canKick(_ player: LeaderboardPlayer) -> Bool {
        guard player.nickname != nickname else { return false }
        guard isOwner || isAdmin else { return false }
        if isGroupOwner(player) { return false }
        if isAdmin && !isOwner && isCoLeader(player) { return false }
        return true
    }

    private func kickPlayer(_ player: LeaderboardPlayer) async {
        do {
            try await LeaderboardAPI.kickMember(groupCode: groupCode, nickname: player.nickname)
            players.removeAll { $0.nickname == player.nickname }
            kickError = nil
        } catch {
            kickError = (error as? AuthError)?.message ?? "Couldn't remove \(player.nickname). Check your connection and try again."
        }
    }

    private func promotePlayer(_ player: LeaderboardPlayer) async {
        do {
            try await LeaderboardAPI.promoteAdmin(groupCode: groupCode, nickname: player.nickname)
            if !adminNicknames.contains(player.nickname) { adminNicknames.append(player.nickname) }
            kickError = nil
        } catch {
            kickError = (error as? AuthError)?.message ?? "Couldn't make \(player.nickname) a co-leader."
        }
    }

    private func demotePlayer(_ player: LeaderboardPlayer) async {
        do {
            try await LeaderboardAPI.demoteAdmin(groupCode: groupCode, nickname: player.nickname)
            adminNicknames.removeAll { $0 == player.nickname }
            kickError = nil
        } catch {
            kickError = (error as? AuthError)?.message ?? "Couldn't remove \(player.nickname) as co-leader."
        }
    }

    /// Claim ownership of this ownerless group (2026-12-05). Refresh
    /// right after so the crown and the kick menu appear at once.
    private func claimOwnership() async {
        do {
            try await LeaderboardAPI.claimOwnership(groupCode: groupCode)
            kickError = nil
            await refresh()
        } catch {
            kickError = (error as? AuthError)?.message ?? "Couldn't claim ownership. Check your connection and try again."
        }
    }

    private func unblockPlayer(_ name: String) async {
        blockedNicknames.remove("\(groupCode):\(name)")
        saveHiddenSets()
        try? await LeaderboardAPI.unblockNickname(groupCode: groupCode, nickname: name)
        await refresh()
    }

    /// React is for a signed-in learner cheering on a board-mate:
    /// a session token, an active child, and never your own row.
    /// Guests just see the stickers.
    private func canReact(to player: LeaderboardPlayer) -> Bool {
        player.nickname != nickname
            && KeychainStore.loadSessionToken() != nil
            && !(UserDefaults.standard.string(forKey: "ghar.account.childId") ?? "").isEmpty
    }

    /// Send one sticker, then show it landing straight away and
    /// refresh for the true counts. The server's own words carry the
    /// failure (daily cap, player left the board, sign-in expired).
    /// Single-shot: if a send is already in flight, a second tap is
    /// ignored — one tap can never fire off several stickers.
    private func sendSticker(to player: LeaderboardPlayer, sticker: String) async {
        guard !sendingSticker else { return }
        guard let childId = UserDefaults.standard.string(forKey: "ghar.account.childId"),
              !childId.isEmpty else {
            reactError = "Sign in first, then pick a learner."
            reactErrorPlayer = player.nickname
            return
        }
        sendingSticker = true
        defer { sendingSticker = false }
        do {
            _ = try await LeaderboardAPI.sendReaction(
                childId: childId, toNickname: player.nickname, sticker: sticker)
            reactError = nil
            reactErrorPlayer = nil
            // Show it landing straight away, then refresh for the
            // true counts (same as the website).
            if let idx = players.firstIndex(where: { $0.nickname == player.nickname }) {
                players[idx].reactions[sticker, default: 0] += 1
            }
            await refresh()
        } catch {
            // AuthError carries the server's detail; anything else is
            // a plain network failure. Pin the error to this player's
            // row so it stays visible after the picker closes.
            reactErrorPlayer = player.nickname
            if let authError = error as? AuthError {
                switch authError {
                case .unauthorized(let detail):
                    reactError = detail ?? "Your sign-in expired — please sign in again."
                case .server(let detail):
                    reactError = detail
                case .network:
                    reactError = "Couldn't send that sticker — check your connection and try again."
                }
            } else {
                reactError = "Couldn't send that sticker — check your connection and try again."
            }
        }
    }

    /// Hide the reported row, then open the mail composer to Som with
    /// the report pre-filled.
    private func sendReport(for player: LeaderboardPlayer) {
        reportedNicknames.insert("\(groupCode):\(player.nickname)")
        saveHiddenSets()
        players.removeAll { $0.nickname == player.nickname }
        let reason = reportReason.trimmingCharacters(in: .whitespaces)
        reportMailSubject = "Ghar report: \(player.nickname) in \(groupCode)"
        reportMailBody = """
            A parent reported a leaderboard player in Ghar.

            Group: \(groupCode)\(groupName.isEmpty ? "" : " (\(groupName))")
            Reported nickname: \(player.nickname)
            Reported by: \(nickname) (group \(groupCode))
            Reason: \(reason.isEmpty ? "(no reason given)" : reason)

            The row is hidden for the reporter. Please review within 24 hours — remove it for everyone or dismiss the report.
            """
        reportingPlayer = nil
        // Let the report sheet dismiss before presenting the
        // composer, or SwiftUI drops the second sheet.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if MFMailComposeViewController.canSendMail() {
                self.showingMailComposer = true
            } else if let url = URL(string: "mailto:\(Self.reportEmail)?subject=\(self.reportMailSubject.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")&body=\(self.reportMailBody.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")") {
                UIApplication.shared.open(url)
            }
        }
    }

    private func reportSheet(for player: LeaderboardPlayer) -> some View {
        VStack(spacing: 20) {
            Text("Report \(player.nickname)?")
                .font(.title3).bold()
            Text("This hides the row for you right away and emails the report to Som, who reviews it within 24 hours. His decision applies to everyone.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            TextField("What happened? (optional)", text: $reportReason, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(3...6)
            Button("Send report") { sendReport(for: player) }
                .buttonStyle(.borderedProminent)
            Button("Cancel") { reportingPlayer = nil }
                .foregroundStyle(.secondary)
        }
        .padding()
        .presentationDetents([.medium])
    }

    private var blockedSheet: some View {
        NavigationStack {
            List {
                if blockedNicknamesInGroup.isEmpty {
                    Text("Nobody blocked in this group.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(blockedNicknamesInGroup, id: \.self) { name in
                        HStack {
                            Text(name).font(.headline)
                            Spacer()
                            Button("Unblock") {
                                Task { await unblockPlayer(name) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Blocked players")
            .toolbar {
                Button("Done") { showingBlockedSheet = false }
            }
        }
        .presentationDetents([.medium])
    }

    private func refresh() async {
        guard !groupCode.isEmpty else { return }
        // Push progress first (the server streak is authoritative),
        // then await our score post, then pull the board. The old
        // debounced fire-and-forget post raced this fetch.
        await SyncEngine.shared.syncNow()
        await LeaderboardSync.shared.syncNow()
        let hadPlayers = !players.isEmpty
        if !hadPlayers { loading = true }
        error = nil; staleNotice = false
        // The backend sleeps when idle — the first request after a while can
        // fail while the server wakes up. Retry a few times before giving up.
        for attempt in 0..<3 {
            if Task.isCancelled { return }
            do {
                let resp = try await LeaderboardAPI.fetchRankings(code: groupCode)
                players = resp.players
                if let fetchedName = resp.name, !fetchedName.isEmpty { groupName = fetchedName }
                ownerNickname = resp.ownerNickname
                adminNicknames = resp.adminNicknames ?? []
                isOwner = resp.isOwner ?? false
                isAdmin = resp.isAdmin ?? false
                // Older servers don't send has_owner — default true so
                // the Claim button never shows against them.
                hasOwner = resp.hasOwner ?? true
                if resp.kicked == true {
                    // We've been removed from this group (kick feature,
                    // 2026-12-05): clear the local identity so the
                    // setup screen shows, and tell the player why.
                    LeaderboardAPI.deleteIdentity()
                    UserDefaults.standard.removeObject(forKey: "ghar.leaderboard.cachedPlayers")
                    groupCode = ""; nickname = ""; groupName = ""; identityChildId = ""; players = []
                    setupStep = 1; nameInput = ""; codeInput = ""; confirmedName = ""
                    ownerNickname = nil; adminNicknames = []; isOwner = false; isAdmin = false
                    loading = false
                    showingKickedAlert = true
                    return
                }
                saveCachedPlayers()
                loading = false
                return
            } catch {
                if attempt < 2 { try? await Task.sleep(nanoseconds: 3_000_000_000) }
            }
        }
        loading = false
        if players.isEmpty {
            error = "Couldn't load the board. Pull to retry."
        } else {
            // Keep showing the last saved board, just flag that it's stale.
            staleNotice = true
        }
    }

    // MARK: - Cached board (so the tab never opens to an error screen)

    private func saveCachedPlayers() {
        if let data = try? JSONEncoder().encode(players) {
            UserDefaults.standard.set(data, forKey: "ghar.leaderboard.cachedPlayers")
        }
    }

    private func loadCachedPlayers() {
        guard players.isEmpty,
              let data = UserDefaults.standard.data(forKey: "ghar.leaderboard.cachedPlayers"),
              let cached = try? JSONDecoder().decode([LeaderboardPlayer].self, from: data)
        else { return }
        players = cached
    }
}

// MARK: - In-app mail composer (leaderboard reports)

/// Wraps MFMailComposeViewController so a report opens inside the app
/// instead of switching to Mail. Falls back to a mailto: URL when Mail
/// isn't set up (handled by the caller).
struct MailComposer: UIViewControllerRepresentable {
    let to: [String]
    let subject: String
    let body: String
    let onDone: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let vc = MFMailComposeViewController()
        vc.setToRecipients(to)
        vc.setSubject(subject)
        vc.setMessageBody(body, isHTML: false)
        vc.mailComposeDelegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let onDone: () -> Void
        init(onDone: @escaping () -> Void) { self.onDone = onDone }
        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
            controller.dismiss(animated: true)
            onDone()
        }
    }
}
