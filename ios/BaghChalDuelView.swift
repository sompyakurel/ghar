import SwiftUI

/// Bagh-Chal board — a friend game against someone in your
/// leaderboard group, played move-by-move through the server,
/// like chess.
///
/// - My side is fixed (goats or tigers, from the game). Goats
///   place 20 goats one per turn, then move one step per turn;
///   tigers step or jump (a jump captures the goat in between —
///   the server works that out). Goats pass only when they have
///   no legal move.
/// - The server is the referee: it validates every move and
///   declares the winner (tigers win at 5 captures, goats win when
///   tigers have no legal move, draw at 300 plies). The app's
///   BaghChalEngine renders the server's board and highlights
///   legal moves, so illegal taps never leave the device.
/// - While you wait, the view checks the server every 8 seconds
///   (the website's poll governor, copied from ChessView).
/// - Resign gives the game to your friend. A finished game shows
///   the result and a Rematch button, and claims the XP.
struct BaghChalDuelView: View {
    let game: FriendGame
    let onDone: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var currentGame: FriendGame
    @State private var engine = BaghChalEngine()
    @State private var selected: BaghPoint?
    @State private var dests: [BaghPoint] = []
    @State private var moveError: String?
    @State private var submitting = false
    @State private var resigning = false
    @State private var showResignConfirm = false
    @State private var pollTimer: Timer?
    @State private var pollStart: Date?
    @State private var pollTicks = 0
    @State private var pollPaused = false
    @State private var rematching = false
    @State private var rematchError: String?
    @State private var newGame: FriendGame?
    // Adaptive music, same as solo Bagh-Chal: synthesized in-app
    // (no audio files), intensity follows the danger.
    @StateObject private var music = BaghChalMusic()
    @State private var musicMuted = false
    @State private var stingerPlayed = false

    init(game: FriendGame, onDone: @escaping () -> Void) {
        self.game = game
        self.onDone = onDone
        self._currentGame = State(initialValue: game)
        self._engine = State(initialValue: BaghChalDuelView.engineFromServer(game.state))
    }

    private var childId: String {
        UserDefaults.standard.string(forKey: "ghar.account.childId") ?? ""
    }

    private var opponentName: String {
        currentGame.opponent.nickname.isEmpty ? "Friend" : currentGame.opponent.nickname
    }

    /// My side: "goats" or "tigers" (the server sends my_side).
    private var mySide: String {
        currentGame.mySide ?? "goats"
    }

    private var isGoats: Bool { mySide == "goats" }

    private var isMyTurn: Bool {
        currentGame.status == "active" && currentGame.myTurn == true
    }

    private var isFinished: Bool {
        currentGame.status != "active"
    }

    /// The Pass button only appears for goats with no goats left
    /// to place and no legal move — the server 422s a pass at any
    /// other time, so it is hidden, not disabled.
    private var canPass: Bool {
        isGoats && isMyTurn && !isFinished && !submitting
            && engine.goatsInHand == 0 && engine.goatMoves().isEmpty
    }

    /// Music intensity follows the danger, same as solo: calm while
    /// placing, drums and speed as the tigers close in, endgame
    /// when the trap is nearly shut.
    private func currentLevel() -> Int {
        if engine.captured >= 3 { return 3 }
        if engine.goatsInHand == 0, engine.tigerMoves().count <= 4 { return 3 }
        if engine.captured >= 2 || engine.plies > 80 { return 2 }
        if engine.goatsInHand == 0 { return 1 }
        return 0
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("🐐🐯 Bagh-Chal vs \(opponentName)")
                    .font(.title2).bold()
                Text(currentGame.statusText)
                    .font(.headline)
                    .foregroundStyle(isMyTurn ? .green : .secondary)
                Text("You are \(isGoats ? "🐐 Goats" : "🐅 Tigers") · Goats in hand: \(engine.goatsInHand) · Captured: \(engine.captured)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                GeometryReader { geo in
                    boardLayer(side: min(geo.size.width, 360))
                        .frame(width: min(geo.size.width, 360), height: min(geo.size.width, 360))
                }
                .frame(height: 360)
                if !music.statusLine.isEmpty {
                    Text(music.statusLine)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .padding(.horizontal)
                }
                if let moveError {
                    Text(moveError).foregroundStyle(.red).font(.caption)
                }
                if submitting {
                    ProgressView("Sending your move…")
                }
                HStack(spacing: 12) {
                    if isFinished {
                        Button("Rematch") { Task { await rematch() } }
                            .buttonStyle(.borderedProminent)
                            .disabled(rematching)
                        // Refresh the hub too — the hub's load() does
                        // not re-run on sheet dismissal, so without
                        // onDone() the row stays stale (audit R9).
                        Button("Done") { onDone(); dismiss() }
                            .buttonStyle(.bordered)
                    } else {
                        if canPass {
                            Button("Pass") { sendMoveDict(["pass": true]) }
                                .buttonStyle(.borderedProminent)
                                .disabled(submitting)
                        }
                        Button("Resign") { showResignConfirm = true }
                            .buttonStyle(.bordered)
                            .disabled(resigning)
                    }
                    Button {
                        musicMuted.toggle()
                        music.isMuted = musicMuted
                    } label: {
                        Label(musicMuted ? "Unmute" : "Music",
                              systemImage: musicMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                    .buttonStyle(.bordered)
                }
                if pollPaused {
                    Button("Check for a move") { poll(restart: true); pollTick() }
                        .buttonStyle(.bordered)
                }
                if let rematchError {
                    Text(rematchError).foregroundStyle(.red).font(.caption)
                }
                if isFinished {
                    Text(resultLine)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Text("Winner +10 XP · the other finisher +2 · a draw +5 each.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
        }
        .alert("Resign this game?", isPresented: $showResignConfirm) {
            Button("Resign", role: .destructive) { Task { await resign() } }
            Button("Keep playing", role: .cancel) { }
        } message: {
            Text("\(opponentName) wins.")
        }
        .onAppear {
            music.start(level: currentLevel())
            Task { await refresh() }
            if !isMyTurn && !isFinished {
                poll(restart: true)
            }
        }
        .onDisappear { stopPoll(); music.stop() }
        .sheet(item: $newGame) { ng in
            FriendGamePlayView(game: ng, pack: nil, onDone: onDone)
        }
    }

    private var resultLine: String {
        if currentGame.status == "abandoned" {
            return "This game closed — no play for 7 days."
        }
        if currentGame.winner == "me" {
            return currentGame.endReason == "resign" ? "🏆 You won — \(opponentName) resigned!" : "🏆 You won!"
        }
        if currentGame.winner == "draw" { return "🤝 It's a draw." }
        return currentGame.endReason == "resign" ? "🏆 \(opponentName) won — you resigned." : "🏆 \(opponentName) won."
    }

    // MARK: - Server state

    /// Rebuild the local engine from the server's board snapshot.
    /// The server's board is a ["r,c": "empty"|"tiger"|"goat"]
    /// dict; the engine is only ever a mirror of it (for rendering
    /// and legal-move highlighting) — the server referees.
    private static func engineFromServer(_ state: FriendGameState?) -> BaghChalEngine {
        var e = BaghChalEngine()
        e.reset()
        if let board = state?.board {
            for (key, value) in board {
                let parts = key.split(separator: ",")
                guard parts.count == 2, let r = Int(parts[0]), let c = Int(parts[1]) else { continue }
                let p = BaghPoint(r: r, c: c)
                switch value {
                case "tiger": e.board[p] = .tiger
                case "goat": e.board[p] = .goat
                default: e.board[p] = .empty
                }
            }
        }
        if let goatsInHand = state?.goatsInHand { e.goatsInHand = goatsInHand }
        if let captured = state?.captured { e.captured = captured }
        if let plies = state?.plies { e.plies = plies }
        return e
    }

    private func applyServerGame(_ updated: FriendGame) {
        // Whether the game was already finished before this update —
        // only claim + refresh the hub on the transition (audit R9).
        let wasFinished = isFinished
        currentGame = updated
        engine = Self.engineFromServer(updated.state)
        // Whose turn the engine thinks it is: my turn + my side,
        // or the opponent's turn + the other side.
        engine.goatTurn = isMyTurn ? isGoats : !isGoats
        selected = nil
        dests = []
        music.setLevel(currentLevel())
        if isFinished {
            stopPoll()
            if !stingerPlayed {
                stingerPlayed = true
                music.playStinger(win: currentGame.winner == "me")
            }
            if !wasFinished {
                // The opponent ended the game while we were polling
                // — claim the reward and refresh the hub now, so the
                // win moment shows the XP and the hub row isn't stale
                // until a manual refresh.
                Task {
                    _ = await FriendGamesAPI.claimRewards(childId: childId)
                    onDone()
                }
            }
        }
    }

    private func refresh() async {
        do {
            let updated = try await FriendGamesAPI.get(childId: childId, gameId: currentGame.id)
            applyServerGame(updated)
        } catch {
            // A failed refresh leaves the board as-is; the poll
            // will try again.
        }
    }

    // MARK: - Moves

    private func tapPoint(_ p: BaghPoint) {
        guard isMyTurn, !isFinished, !submitting else { return }
        if isGoats {
            if engine.goatsInHand > 0 {
                // Placement: any empty point.
                guard engine.board[p] == .empty else { return }
                sendMoveDict(["place": [p.r, p.c]])
                return
            }
            // Movement: tap a goat, then a green destination.
            if let s = selected {
                if p == s {
                    selected = nil; dests = []
                    return
                }
                if dests.contains(p) {
                    sendMoveDict(["move": [[s.r, s.c], [p.r, p.c]]])
                    selected = nil; dests = []
                    return
                }
            }
            if engine.board[p] == .goat {
                selected = p
                dests = engine.goatMoves().filter { $0.src == p }.map(\.dst)
            } else {
                selected = nil; dests = []
            }
        } else {
            // Tigers: tap a tiger, then a destination. The move is
            // looked up in the engine's legal list so the capture
            // is always right (the server works it out anyway).
            if let s = selected,
               let m = engine.tigerMoves().first(where: { $0.src == s && $0.dst == p }) {
                sendMoveDict(["move": [[m.src.r, m.src.c], [m.dst.r, m.dst.c]]])
                selected = nil; dests = []
                return
            }
            if engine.board[p] == .tiger {
                selected = p
                dests = engine.tigerMoves().filter { $0.src == p }.map(\.dst)
            } else {
                selected = nil; dests = []
            }
        }
    }

    private func sendMoveDict(_ move: [String: Any]) {
        selected = nil
        dests = []
        submitting = true
        Task {
            do {
                let updated = try await FriendGamesAPI.moveDict(childId: childId, gameId: currentGame.id, move: move)
                submitting = false
                applyServerGame(updated)
                if updated.status != "active" {
                    _ = await FriendGamesAPI.claimRewards(childId: childId)
                } else {
                    // Now it's their turn — start polling for the reply.
                    poll(restart: true)
                }
                onDone()
            } catch {
                submitting = false
                // The server is the referee: a 422 means the move was
                // illegal after all — reload the true board.
                moveError = (error as? AuthError)?.message ?? "That move didn't go through."
                await refresh()
            }
        }
    }

    // MARK: - Polling for the opponent's move

    /// The website's poll governor (friends.js, copied from
    /// ChessView): first 10 minutes every 8s, minutes 10–60 every
    /// ~32s, after an hour it stops and offers a tap to resume.
    private func poll(restart: Bool) {
        stopPoll()
        if restart || pollStart == nil {
            pollStart = Date()
            pollTicks = 0
            pollPaused = false
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { _ in
            Task { @MainActor in pollTick() }
        }
    }

    private func stopPoll() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func pollTick() {
        guard !isFinished else { stopPoll(); return }
        pollTicks += 1
        let mins = Date().timeIntervalSince(pollStart ?? Date()) / 60
        if mins >= 60 {
            stopPoll()
            pollPaused = true
            return
        }
        if mins >= 10 && pollTicks % 4 != 0 { return }
        Task {
            let before = engine.plies
            await refresh()
            if engine.plies != before {
                // They moved. If it's my turn now, stop polling.
                if isMyTurn { stopPoll() }
            }
            if isFinished { stopPoll() }
        }
    }

    // MARK: - Resign / rematch

    private func resign() async {
        resigning = true
        defer { resigning = false }
        do {
            let updated = try await FriendGamesAPI.resign(childId: childId, gameId: currentGame.id)
            applyServerGame(updated)
            _ = await FriendGamesAPI.claimRewards(childId: childId)
            onDone()
        } catch {
            moveError = (error as? AuthError)?.message ?? "Couldn't resign right now."
        }
    }

    private func rematch() async {
        rematching = true
        rematchError = nil
        defer { rematching = false }
        do {
            newGame = try await FriendGamesAPI.rematch(childId: childId, gameId: currentGame.id)
            onDone()
        } catch {
            rematchError = (error as? AuthError)?.message ?? "Could not start a rematch."
        }
    }

    // MARK: - The board (copied from the solo BaghChalView)

    private func boardLayer(side: CGFloat) -> some View {
        let pad: CGFloat = 34
        let step = max(0, side - pad * 2) / 4
        func xy(_ p: BaghPoint) -> CGPoint {
            CGPoint(x: pad + CGFloat(p.c) * step, y: pad + CGFloat(p.r) * step)
        }
        return ZStack {
            // Board lines (each segment once).
            Path { path in
                for (a, b) in BaghChalEngine.segments() {
                    path.move(to: xy(a))
                    path.addLine(to: xy(b))
                }
            }
            .stroke(Color.brown.opacity(0.7), lineWidth: 2)

            // Intersection points.
            ForEach(0..<25, id: \.self) { i in
                let p = BaghPoint(r: i / 5, c: i % 5)
                Circle()
                    .fill(Color.brown.opacity(0.9))
                    .frame(width: 7, height: 7)
                    .position(xy(p))
            }

            // Placement-phase targets: faint dots on empty points.
            if engine.goatsInHand > 0, isMyTurn, isGoats {
                ForEach(engine.placements(), id: \.self) { p in
                    Circle()
                        .fill(Color.green.opacity(0.25))
                        .frame(width: step * 0.5, height: step * 0.5)
                        .position(xy(p))
                }
            }

            // Legal destinations for the selected piece.
            ForEach(dests, id: \.self) { p in
                Circle()
                    .fill(Color.green.opacity(0.55))
                    .frame(width: step * 0.42, height: step * 0.42)
                    .position(xy(p))
            }

            // Pieces.
            ForEach(0..<25, id: \.self) { i in
                let p = BaghPoint(r: i / 5, c: i % 5)
                if let piece = engine.board[p], piece != .empty {
                    pieceView(piece, selected: selected == p)
                        .frame(width: step * 0.66, height: step * 0.66)
                        .position(xy(p))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { loc in
            // Nearest point within half a step.
            var best: BaghPoint?
            var bestDist = step * 0.55
            for r in 0..<5 {
                for c in 0..<5 {
                    let p = BaghPoint(r: r, c: c)
                    let d = hypot(loc.x - xy(p).x, loc.y - xy(p).y)
                    if d < bestDist { bestDist = d; best = p }
                }
            }
            if let p = best { tapPoint(p) }
        }
        .animation(.easeInOut(duration: 0.25), value: engine)
        .disabled(!isMyTurn || isFinished || submitting)
    }

    @ViewBuilder
    private func pieceView(_ piece: BaghPiece, selected: Bool) -> some View {
        ZStack {
            Circle()
                .fill(piece == .tiger ? Color.orange : Color.white)
                .overlay(Circle().stroke(piece == .tiger ? Color.orange.opacity(0.6) : Color.gray.opacity(0.5), lineWidth: 2))
                .shadow(radius: 2)
            Text(piece == .tiger ? "🐯" : "🐐")
                .font(.system(size: 30))
        }
        .overlay {
            if selected {
                Circle().stroke(Color.blue, lineWidth: 4)
            }
        }
    }
}
