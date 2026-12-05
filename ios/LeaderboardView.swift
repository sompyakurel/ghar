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
    private static let key = "ghar.quiz.missed"
    private static let defaults = UserDefaults.standard

    static var all: [String: Int] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: Int].self, from: data)
        else { return [:] }
        return decoded
    }

    private static func save(_ m: [String: Int]) {
        if let data = try? JSONEncoder().encode(m) {
            defaults.set(data, forKey: key)
        }
    }

    /// A card solved after a wrong try — one more miss for this word.
    static func noteMiss(_ id: String) {
        var m = all
        m[id, default: 0] += 1
        save(m)
    }

    /// A clean first-try solve — one miss paid back off. At zero the
    /// word leaves the shaky list.
    static func noteMastered(_ id: String) {
        var m = all
        guard let count = m[id] else { return }
        if count <= 1 { m.removeValue(forKey: id) } else { m[id] = count - 1 }
        save(m)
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
private struct RankingsResponse: Decodable {
    let code: String
    let name: String?
    let players: [LeaderboardPlayer]
}

enum LeaderboardAPI {
    static let base = "https://backend-patient-wave-3724.fly.dev"

    static func createGroup(name: String) async throws -> (code: String, name: String?) {
        var req = URLRequest(url: URL(string: base + "/leaderboard/group")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["name": name])
        let (data, _) = try await URLSession.shared.data(for: req)
        let resp = try JSONDecoder().decode(GroupResponse.self, from: data)
        return (resp.code, resp.name)
    }

    static func joinCheck(code: String) async throws -> Bool {
        let url = URL(string: base + "/leaderboard/\(code.uppercased())")!
        let (_, resp) = try await URLSession.shared.data(from: url)
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    static func fetchRankings(code: String) async throws -> (players: [LeaderboardPlayer], name: String?) {
        let url = URL(string: base + "/leaderboard/\(code.uppercased())")!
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
        let decoded = try JSONDecoder().decode(RankingsResponse.self, from: data)
        return (decoded.players, decoded.name)
    }

    static func submitScore(groupCode: String, nickname: String) async {
        let d = UserDefaults.standard
        let completed: Set<String> =
            (try? JSONDecoder().decode(Set<String>.self,
                from: d.data(forKey: "ghar.missions.completed") ?? Data())) ?? []
        let body: [String: Any] = [
            "group_code": groupCode,
            "nickname": nickname,
            "xp": d.integer(forKey: "ghar.xp.total"),
            "quiz_streak_best": QuizStats.streakBest,
            "quiz_correct_total": QuizStats.correctTotal,
            "missions_done": completed.count,
            "day_streak": d.integer(forKey: "ghar.streak.count"),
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
        var components = URLComponents(string: base + "/leaderboard/\(groupCode.uppercased())/score")!
        components.queryItems = [URLQueryItem(name: "nickname", value: nickname)]
        var req = URLRequest(url: components.url!)
        req.httpMethod = "DELETE"
        let (_, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
    }

    /// Block a nickname in this group (parent session required). The
    /// server hides that player's row for this parent on every device.
    static func blockNickname(groupCode: String, nickname: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["nickname": nickname])
        _ = try await AuthService.shared.authorizedData(
            path: "/leaderboard/\(groupCode.uppercased())/block",
            method: "POST", jsonBody: body)
    }

    /// Undo a block (parent session required).
    static func unblockNickname(groupCode: String, nickname: String) async throws {
        let encoded = nickname.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? nickname
        _ = try await AuthService.shared.authorizedData(
            path: "/leaderboard/\(groupCode.uppercased())/block?nickname=\(encoded)",
            method: "DELETE", jsonBody: nil)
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
            let (players, fetchedName) = try await LeaderboardAPI.fetchRankings(code: code)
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
            // like the website's friends.js renderHub. The link is
            // programmatic (isActive) so a tapped duel notification
            // can push the hub from anywhere, not only when the parent
            // taps this row by hand.
            NavigationLink(isActive: $showFriendGames) {
                FriendGamesView(pack: pack)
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
                                // Sticker picker (2026-12-03, fixed):
                                // the old single-row HStack of five small
                                // buttons overflowed the row width, so
                                // taps landed on the wrong sticker —
                                // everything registered as बबाल! (the
                                // first/leftmost one). Now a wrapping grid
                                // with big, well-separated buttons, and the
                                // sticker is resolved by INDEX at tap time
                                // (STICKERS[i]), never a captured loop
                                // value, so the tapped sticker is the one
                                // that sends. Matches the website, which
                                // never had this problem.
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 10)], spacing: 10) {
                                    ForEach(STICKERS.indices, id: \.self) { i in
                                        Button(STICKERS[i]) {
                                            reactingTo = nil
                                            Task { await sendSticker(to: player, sticker: STICKERS[i]) }
                                        }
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
                            Button("Report") {
                                reportReason = ""
                                reportingPlayer = player
                            }
                            Button("Block", role: .destructive) {
                                Task { await blockPlayer(player) }
                            }
                        }
                    }
                }
                .listStyle(.plain)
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
        // Push our latest stats first, then pull the board.
        LeaderboardSync.shared.syncSoon()
        let hadPlayers = !players.isEmpty
        if !hadPlayers { loading = true }
        error = nil; staleNotice = false
        // The backend sleeps when idle — the first request after a while can
        // fail while the server wakes up. Retry a few times before giving up.
        for attempt in 0..<3 {
            if Task.isCancelled { return }
            do {
                let (fetched, fetchedName) = try await LeaderboardAPI.fetchRankings(code: groupCode)
                players = fetched
                if let fetchedName, !fetchedName.isEmpty { groupName = fetchedName }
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
