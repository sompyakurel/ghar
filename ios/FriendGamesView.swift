import SwiftUI

/// Play with friends — the friend-games hub.
///
/// Challenges a friend in the learner's leaderboard group to one of
/// the seven games, and lists every game (active, finished, closed).
/// Mirrors the website's friends.js renderHub + gameRow.
///
/// - Board games (chess, baghchal): alternate moves through the
///   server; tapping Open takes you to the board.
/// - Duels (quiz, balloon, memory, scramble, places): each player
///   plays their own run of the identical server-issued challenge;
///   tapping Play takes you to the duel.
/// - Free tier (Som's final rule, 2026-11-13): a free account may
///   start AND join only Balloon Pop, Memory Match and Quiz Blitz.
///   Chess, Bagh-Chal, Word Scramble and Places Quiz are premium at
///   both doors — they show a lock until Premium is unlocked.
/// - Rewards are claimed when the hub opens (and when a game ends):
///   winner +10 XP, the other finisher +2, a draw +5 each.
struct FriendGamesView: View {
    let pack: ContentPack?
    @ObservedObject private var premium = PremiumManager.shared

    @State private var friends: FriendList?
    @State private var games: [FriendGame] = []
    @State private var claimedXP: Int = 0
    @State private var loading = true
    @State private var errorMessage: String?

    // Challenge form state.
    @State private var selectedFriendId: String = ""
    @State private var selectedGame: FriendGameID = .quiz
    @State private var selectedSide: String = "random"
    @State private var selectedCount: Int = 5
    @State private var challenging = false
    @State private var challengeError: String?

    // Navigation to a game.
    @State private var activeGame: FriendGame?
    @State private var showPaywall = false

    private var childId: String {
        UserDefaults.standard.string(forKey: "ghar.account.childId") ?? ""
    }

    private var isSignedIn: Bool {
        KeychainStore.loadSessionToken() != nil && !childId.isEmpty
    }

    private var others: [FriendMember] {
        (friends?.members ?? []).filter { !$0.isMe }
    }

    /// The most recent game waiting on this player: a board game where
    /// it's my move, or a duel where the opponent has played and I
    /// haven't. Drives the in-app 'your turn' banner at the top of the
    /// hub — the in-app half of the game-notification pair (the push is
    /// the half for when the app isn't open).
    private var actionGame: FriendGame? {
        games.filter { game in
            guard game.status == "active" else { return false }
            // Premium friend games stay locked for free accounts at every door.
            guard let gid = game.gameID,
                  FriendGamesAPI.canPlay(gid, isUnlocked: premium.isUnlocked) else { return false }
            if game.kind == .board { return game.myTurn == true }
            // Matches statusText: any active duel I haven't played yet.
            return game.iPlayed != true
        }.max(by: { ($0.updatedAt ?? 0) < ($1.updatedAt ?? 0) })
    }

    /// Open the game a tapped notification pointed at. Called after the
    /// list loads and whenever a notification arrives while the hub is
    /// visible. Clears the pending id once the game is found — and also
    /// when it is NOT found, so a stale id never pops open a game later.
    /// If the game belongs to a different child of this parent (the
    /// notification carries that child's id), switch to that child and
    /// reload — the next load finds it. The pending id is in-memory
    /// (PushManager), not a UserDefaults key, so the learner switch's
    /// wipeLocalProgress doesn't erase it mid-flight.
    @State private var pendingRefreshedId: String?

    private func openPendingGame() {
        // Don't race the initial load — load() calls openPendingGame() itself
        // once the list is in.
        guard !loading else { return }
        guard let pending = PushManager.shared.pendingGameId else { return }
        if let game = games.first(where: { $0.id == pending }) {
            PushManager.shared.pendingGameId = nil
            PushManager.shared.pendingChildId = nil
            pendingRefreshedId = nil
            if let gid = game.gameID,
               !FriendGamesAPI.canPlay(gid, isUnlocked: premium.isUnlocked) {
                showPaywall = true
            } else {
                activeGame = game
            }
            return
        }
        if let targetChild = PushManager.shared.pendingChildId,
           targetChild != childId,
           let child = AuthService.shared.children.first(where: { $0.id == targetChild }) {
            PushManager.shared.pendingChildId = nil
            Task {
                await SyncEngine.shared.switchToChild(childId: targetChild, name: child.name)
                await load()
            }
            return
        }
        // Game might have just been created while the hub was already open:
        // refresh once before giving up on the deep link.
        if pendingRefreshedId != pending {
            pendingRefreshedId = pending
            Task { await load() }
            return
        }
        PushManager.shared.pendingGameId = nil
        PushManager.shared.pendingChildId = nil
        pendingRefreshedId = nil
    }

    var body: some View {
        Group {
            if !isSignedIn {
                VStack(spacing: 16) {
                    Text("🎮").font(.system(size: 64))
                    Text("Play with friends")
                        .font(.title2).bold()
                    Text("Sign in with your parent account, then pick a learner — your leaderboard group is your friends list.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .font(.subheadline)
                        .padding(.horizontal)
                }
                .padding()
            } else if loading && friends == nil && games.isEmpty {
                ProgressView("Loading friends…")
            } else {
                List {
                    if claimedXP > 0 {
                        Section {
                            Label("⭐ +\(claimedXP) XP from friend games added to your total!", systemImage: "star.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                    if let errorMessage {
                        Section {
                            Text(errorMessage).foregroundStyle(.red)
                            Button("Try again") { Task { await load() } }
                        }
                    }
                    if friends == nil {
                        // Load failed — the error section above explains; don't
                        // claim the group is empty.
                        EmptyView()
                    } else if friends?.groupCode.isEmpty == true {
                        Section {
                            Text("Your leaderboard group is your friends list. Create or join a group on the Leaderboard tab, then come back here to challenge each other.")
                                .foregroundStyle(.secondary)
                        }
                    } else if others.isEmpty {
                        Section {
                            Text("Nobody else is in your group yet. Share your group code — when a friend joins, you can challenge them to chess, Bagh-Chal and duels right here.")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Section("Challenge a friend") {
                            Picker("Friend", selection: $selectedFriendId) {
                                ForEach(others) { member in
                                    Text("👤 \(member.nickname)").tag(member.childId)
                                }
                            }
                            Picker("Game", selection: $selectedGame) {
                                ForEach(FriendGameID.allCases, id: \.self) { game in
                                    let locked = !FriendGamesAPI.canPlay(game, isUnlocked: PremiumManager.shared.isUnlocked)
                                    Text("\(game.icon) \(game.name)\(locked ? " 🔒" : "")")
                                        .tag(game)
                                }
                            }
                            .onChange(of: selectedGame) {
                                selectedSide = "random"
                                selectedCount = 5
                            }
                            if let sides = selectedGame.sideChoices {
                                Picker("Side", selection: $selectedSide) {
                                    ForEach(sides, id: \.value) { side in
                                        Text(side.label).tag(side.value)
                                    }
                                }
                            }
                            if let counts = selectedGame.questionCounts {
                                Picker("Questions", selection: $selectedCount) {
                                    ForEach(counts, id: \.self) { count in
                                        Text("\(count) questions").tag(count)
                                    }
                                }
                            }
                            if !FriendGamesAPI.canPlay(selectedGame, isUnlocked: premium.isUnlocked) {
                                Text("🔒 \(selectedGame.name) is part of Ghar Premium — on the free tier, friends play Balloon Pop, Memory Match and Quiz Blitz.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                let priceLabel = premium.product.map { " · \($0.displayPrice) one-time" } ?? " · one-time"
                                Button("🔓 Unlock Premium\(priceLabel)") {
                                    showPaywall = true
                                }
                                .buttonStyle(.borderedProminent)
                            } else {
                                Button(challenging ? "Starting…" : "Challenge") {
                                    Task { await challenge() }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(challenging || selectedFriendId.isEmpty)
                            }
                            if let challengeError {
                                Text(challengeError).foregroundStyle(.red).font(.caption)
                            }
                        }
                    }
                    Section("Your games") {
                        if let action = actionGame {
                            Button {
                                activeGame = action
                            } label: {
                                HStack {
                                    Text("🟢 Your turn in \(action.gameID?.name ?? action.game) vs \(action.opponent.nickname)")
                                        .font(.subheadline).bold()
                                    Spacer()
                                    Text("Play")
                                        .font(.subheadline).bold()
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.accentColor)
                                        .foregroundStyle(.white)
                                        .clipShape(Capsule())
                                }
                            }
                            .buttonStyle(.plain)
                        }
                        if games.isEmpty {
                            Text("No games yet — challenge a friend above!")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(games) { game in
                                FriendGameRow(game: game, pack: pack, isUnlocked: premium.isUnlocked, onOpen: { activeGame = game })
                            }
                        }
                    }
                }
                .refreshable { await load() }
            }
        }
        .navigationTitle("Play with friends")
        .task { await load() }
        .onReceive(PushManager.shared.$pendingGameId) { newValue in
            // @Published emits in willSet, so the stored value is still the
            // old one here — hop to the next runloop turn before reading it.
            guard newValue != nil else { return }
            DispatchQueue.main.async { openPendingGame() }
        }
        .sheet(item: $activeGame) { game in
            FriendGamePlayView(game: game, pack: pack, onDone: { Task { await load() } })
        }
        .sheet(isPresented: $showPaywall) { PaywallView() }
    }

    private func load() async {
        guard isSignedIn else { loading = false; return }
        loading = true
        errorMessage = nil
        // Claim any XP won in friend games first, like the website.
        claimedXP = await FriendGamesAPI.claimRewards(childId: childId)
        do {
            friends = try await FriendGamesAPI.friends(childId: childId)
            // Drop a stale selection (friend left / was kicked).
            if !selectedFriendId.isEmpty,
               !(friends?.members ?? []).contains(where: { !$0.isMe && $0.childId == selectedFriendId }) {
                selectedFriendId = ""
            }
            if selectedFriendId.isEmpty {
                selectedFriendId = (friends?.members ?? []).first(where: { !$0.isMe })?.childId ?? ""
            }
            // A free account defaults to a free game, like the website — but
            // only when the current pick is locked (don't clobber balloon/memory).
            if !FriendGamesAPI.canPlay(selectedGame, isUnlocked: PremiumManager.shared.isUnlocked) {
                selectedGame = .quiz
            }
            games = try await FriendGamesAPI.games(childId: childId)
        } catch {
            errorMessage = (error as? AuthError)?.message ?? "Couldn't load your friend games. Check your connection."
        }
        loading = false
        // A tapped game notification may have arrived before the list
        // loaded — open it now that we know the games.
        openPendingGame()
    }

    private func challenge() async {
        guard !selectedFriendId.isEmpty else { return }
        challenging = true
        challengeError = nil
        defer { challenging = false }
        do {
            let game = try await FriendGamesAPI.create(
                childId: childId, opponentChildId: selectedFriendId, game: selectedGame,
                side: selectedGame.sideChoices == nil ? nil : selectedSide,
                questionCount: selectedGame.questionCounts == nil ? nil : selectedCount,
                isUnlocked: PremiumManager.shared.isUnlocked)
            await load()
            // Open the new game right away, if the app can play it.
            if game.gameID?.isPlayableInApp == true {
                activeGame = game
            }
        } catch {
            challengeError = (error as? AuthError)?.message ?? "Could not start the game."
        }
    }
}

/// One row in the hub's game list.
private struct FriendGameRow: View {
    let game: FriendGame
    let pack: ContentPack?
    let isUnlocked: Bool
    let onOpen: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(game.gameID?.icon ?? "🎮") \(game.gameID?.name ?? game.game) vs \(game.opponent.nickname)")
                    .font(.headline)
                Text(game.statusText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if !game.scoreText.isEmpty {
                    Text(game.scoreText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if game.status == "active" {
                if let gameID = game.gameID, gameID.isPlayableInApp {
                    let playable = game.kind == .board ? true : (game.iPlayed != true)
                    let tierLocked = !FriendGamesAPI.canPlay(gameID, isUnlocked: isUnlocked)
                    if tierLocked {
                        Text("🔒 Premium").font(.caption).foregroundStyle(.secondary)
                    } else if playable {
                        let label = game.kind == .board ? (game.myTurn == true ? "Open" : "View") : "Play"
                        Button(label) { onOpen() }
                            .buttonStyle(.bordered)
                    }
                } else {
                    Text("Play on gharlearn.com").font(.caption).foregroundStyle(.secondary)
                }
            } else if let gameID = game.gameID, gameID.isPlayableInApp, FriendGamesAPI.canPlay(gameID, isUnlocked: isUnlocked) {
                Button("Rematch") { onOpen() }
                    .buttonStyle(.bordered)
            }
        }
    }
}

/// Routes a game to its native play view. Board games open the
/// chess board; duels open their duel view. A finished game opens
/// its result view (with a Rematch button) instead.
struct FriendGamePlayView: View {
    let game: FriendGame
    let pack: ContentPack?
    let onDone: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if game.status != "active" {
                    FriendGameResultView(game: game, pack: pack, onDone: onDone)
                } else if game.game == "chess" {
                    ChessView(game: game, onDone: onDone)
                } else if game.game == "memory" {
                    MemoryMatchDuelView(game: game, pack: pack, onDone: onDone)
                } else if game.game == "scramble" {
                    WordScrambleDuelView(game: game, pack: pack, onDone: onDone)
                } else if game.game == "baghchal" {
                    BaghChalDuelView(game: game, onDone: onDone)
                } else if game.game == "quiz" {
                    QuizBlitzDuelView(game: game, pack: pack, onDone: onDone)
                } else if game.game == "balloon" {
                    BalloonPopDuelView(game: game, pack: pack, onDone: onDone)
                } else if game.game == "places" {
                    PlacesQuizDuelView(game: game, pack: pack, onDone: onDone)
                } else {
                    VStack(spacing: 16) {
                        Text("🎮").font(.system(size: 64))
                        Text("Play on the website")
                            .font(.title2).bold()
                        Text("This game isn't in the app yet — open it on gharlearn.com to play.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .font(.subheadline)
                            .padding(.horizontal)
                        Button("Done") { dismiss() }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding()
                }
            }
            .navigationTitle(game.gameID?.name ?? "Friend game")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}

/// The result of a finished (or abandoned) game, with a Rematch
/// button. Claiming rewards happens here too, so a win always pays.
struct FriendGameResultView: View {
    let game: FriendGame
    let pack: ContentPack?
    let onDone: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var rematching = false
    @State private var rematchError: String?
    @State private var newGame: FriendGame?

    private var childId: String {
        UserDefaults.standard.string(forKey: "ghar.account.childId") ?? ""
    }

    /// A rematch of a Premium game is Premium-gated (audit R18).
    /// The hub row gates it, but the result screen's Rematch button
    /// did not — a free user holding a finished premium game (e.g.
    /// Premium lapsed after playing) could rematch straight from
    /// here. Same canPlay rule as create().
    private var rematchLocked: Bool {
        guard let gameID = game.gameID else { return false }
        return !FriendGamesAPI.canPlay(gameID, isUnlocked: PremiumManager.shared.isUnlocked)
    }

    var body: some View {
        VStack(spacing: 20) {
            Text(game.status == "abandoned" ? "💤" : (game.winner == "me" ? "🏆" : game.winner == "draw" ? "🤝" : "🏆"))
                .font(.system(size: 64))
            Text(game.statusText)
                .font(.title2).bold()
                .multilineTextAlignment(.center)
            if !game.scoreText.isEmpty {
                Text(game.scoreText)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if game.status == "finished" {
                Text("Winner +10 XP · the other finisher +2 · a draw +5 each.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if game.status == "abandoned" {
                Text("This game closed — no play for 7 days.")
                    .foregroundStyle(.secondary)
            }
            Button(rematching ? "Starting…" : "Rematch") {
                Task { await rematch() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(rematching || game.status == "active" || rematchLocked)
            if rematchLocked, let gameID = game.gameID {
                Text("🔒 \(gameID.name) is part of Ghar Premium — on the free tier, friends play Balloon Pop, Memory Match and Quiz Blitz.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button("Done") {
                onDone()
                dismiss()
            }
            .buttonStyle(.bordered)
            if let rematchError {
                Text(rematchError).foregroundStyle(.red).font(.caption)
            }
        }
        .padding()
        .task {
            // A finished game pays its rewards when it's viewed.
            _ = await FriendGamesAPI.claimRewards(childId: childId)
        }
        .sheet(item: $newGame) { ng in
            FriendGamePlayView(game: ng, pack: pack, onDone: onDone)
        }
    }

    private func rematch() async {
        // Defense-in-depth (audit R18): the button is disabled when
        // locked, but never start a premium rematch from a free
        // account even if this is reached another way.
        guard !rematchLocked else { return }
        rematching = true
        rematchError = nil
        defer { rematching = false }
        do {
            newGame = try await FriendGamesAPI.rematch(childId: childId, gameId: game.id)
            onDone()
        } catch {
            rematchError = (error as? AuthError)?.message ?? "Could not start a rematch."
        }
    }
}
