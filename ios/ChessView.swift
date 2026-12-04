import SwiftUI

/// Chess — a friend game against someone in your leaderboard group.
///
/// The board is the server's: the game state (FEN) comes from the
/// backend, moves go to the server as UCI ("e2e4", "e7e8q"), and the
/// server (python-chess) is the referee — it validates every move
/// and declares the winner. The app's ChessEngine renders the FEN
/// and highlights legal moves, so illegal taps never leave the
/// device.
///
/// - The board is shown from your side's perspective (your pieces
///   at the bottom).
/// - Tap one of your pieces to see its legal moves (green dots);
///   tap a destination to move. A pawn reaching the last rank asks
///   which piece to promote to.
/// - While you wait for your friend, the view checks the server
///   every 8 seconds (the website's poll governor: first 10 minutes
///   every 8s, minutes 10–60 every ~32s, after an hour it stops and
///   offers a "Check for a move" button — the game itself is
///   untouched, it lives on under the 7-day rule).
/// - Resign gives the game to your friend. A finished game shows
///   the result and a Rematch button, and claims the XP.
struct ChessView: View {
    let game: FriendGame
    let onDone: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var currentGame: FriendGame
    @State private var position: ChessPosition
    @State private var selected: ChessSquare?
    @State private var legalTargets: [ChessMove] = []
    @State private var lastMove: ChessMove?
    @State private var promotionPending: ChessMove?
    @State private var moveError: String?
    @State private var submitting = false
    @State private var resigning = false
    @State private var showResignConfirm = false
    @State private var showResult = false
    @State private var pollTimer: Timer?
    @State private var pollStart: Date?
    @State private var pollTicks = 0
    @State private var pollPaused = false
    @State private var rematching = false
    @State private var rematchError: String?
    @State private var newGame: FriendGame?
    // Music + move sounds, same as solo chess (ChessMusic: a gentle
    // pentatonic loop, synthesized in-app, no audio files).
    @StateObject private var music = ChessMusic()
    // The UCI of the last move a sound already played for, so a
    // refresh of the same position doesn't replay the move sound.
    @State private var lastSfxUci: String?
    @State private var sfxEndPlayed = false

    /// Board theme + piece set, shared with solo chess (the choice
    /// is made in the solo view's "Board & pieces" section and
    /// stored under the website's keys, so it carries over here).
    @AppStorage(ChessThemeStore.themeKey) private var boardThemeRaw = "classic"
    @AppStorage(ChessThemeStore.pieceSetKey) private var pieceSetRaw = "classic"
    private var boardTheme: ChessBoardTheme {
        ChessBoardTheme(rawValue: boardThemeRaw) ?? .classic
    }
    private var pieceSet: ChessPieceSet {
        ChessPieceSet(rawValue: pieceSetRaw) ?? .classic
    }

    init(game: FriendGame, onDone: @escaping () -> Void) {
        self.game = game
        self.onDone = onDone
        self._currentGame = State(initialValue: game)
        self._position = State(initialValue: ChessPosition(fen: game.state?.fen ?? ChessPosition.startFEN))
    }

    private var childId: String {
        UserDefaults.standard.string(forKey: "ghar.account.childId") ?? ""
    }

    private var opponentName: String {
        currentGame.opponent.nickname.isEmpty ? "Friend" : currentGame.opponent.nickname
    }

    /// My colour: "white" or "black" (the server sends my_side).
    private var myColor: ChessColor {
        currentGame.mySide == "black" ? .black : .white
    }

    private var isMyTurn: Bool {
        currentGame.status == "active" && currentGame.myTurn == true
    }

    private var isFinished: Bool {
        currentGame.status != "active"
    }

    /// Files/ranks in display order: from my side's perspective, so
    /// my pieces sit at the bottom.
    private var displayRanks: [Int] {
        myColor == .white ? Array((0...7).reversed()) : Array(0...7)
    }
    private var displayFiles: [Int] {
        myColor == .white ? Array(0...7) : Array((0...7).reversed())
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("♟️ Chess vs \(opponentName)")
                    .font(.title2).bold()
                Text("You are \(myColor == .white ? "♔ White" : "♚ Black") — your pieces are at the bottom")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(currentGame.statusText)
                    .font(.headline)
                    .foregroundStyle(isMyTurn ? .green : .secondary)
                if position.isInCheck(position.turn) {
                    Text("⚠️ Check!")
                        .font(.headline)
                        .foregroundStyle(.red)
                }
                chessBoard
                if !music.statusLine.isEmpty {
                    Text(music.statusLine).foregroundStyle(.red).font(.caption)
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
                        Button("Resign") { showResignConfirm = true }
                            .buttonStyle(.bordered)
                            .disabled(resigning)
                    }
                    Button(music.musicOn ? "🎵 Music: On" : "🎵 Music: Off") {
                        music.musicOn.toggle()
                        if music.musicOn { music.start() } else { music.stop() }
                    }
                    .buttonStyle(.bordered)
                    Button(music.sfxOn ? "🔊 Sounds: On" : "🔇 Sounds: Off") {
                        music.sfxOn.toggle()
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
        .alert("Promote to", isPresented: Binding(
            get: { promotionPending != nil },
            set: { if !$0 { promotionPending = nil } }
        )) {
            Button("♕ Queen") { confirmPromotion(.queen) }
            Button("♖ Rook") { confirmPromotion(.rook) }
            Button("♗ Bishop") { confirmPromotion(.bishop) }
            Button("♘ Knight") { confirmPromotion(.knight) }
            Button("Cancel", role: .cancel) { promotionPending = nil }
        } message: {
            Text("Your pawn reached the last rank.")
        }
        .alert("Resign this game?", isPresented: $showResignConfirm) {
            Button("Resign", role: .destructive) { Task { await resign() } }
            Button("Keep playing", role: .cancel) { }
        } message: {
            Text("\(opponentName) wins.")
        }
        .onAppear {
            music.start()
            // The opponent may already have moved since the hub loaded.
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

    // MARK: - The board

    private var chessBoard: some View {
        VStack(spacing: 0) {
            ForEach(displayRanks, id: \.self) { rank in
                HStack(spacing: 0) {
                    ForEach(displayFiles, id: \.self) { file in
                        let square = ChessSquare(file: file, rank: rank)
                        chessSquare(square)
                    }
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(.systemGray3), lineWidth: 1))
    }

    private func chessSquare(_ square: ChessSquare) -> some View {
        let isLight = (square.file + square.rank) % 2 == 1
        let isSelected = selected == square
        let isTarget = legalTargets.contains(where: { $0.to == square })
        let isLastMove = lastMove?.from == square || lastMove?.to == square
        let piece = position.piece(at: square)
        let isInCheckSquare = piece?.kind == .king && piece?.color == position.turn && position.isInCheck(position.turn)
        return Button {
            tapSquare(square)
        } label: {
            ZStack {
                Rectangle()
                    .fill(isSelected ? Color.yellow.opacity(0.6)
                          : isLastMove ? Color.yellow.opacity(0.35)
                          : isLight ? boardTheme.sqLight
                                    : boardTheme.sqDark)
                if isInCheckSquare {
                    Rectangle().fill(Color.red.opacity(0.45))
                }
                if let piece {
                    // The selected piece set's artwork (bundled PNG),
                    // falling back to the Unicode glyph until the art
                    // is bundled — same as the solo board.
                    ChessPieceArt(piece: piece, set: pieceSet, size: 36)
                }
                if isTarget {
                    Circle()
                        .fill(Color.green.opacity(0.7))
                        .frame(width: piece == nil ? 14 : 34)
                        .opacity(piece == nil ? 1.0 : 0.45)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!isMyTurn || isFinished || submitting)
    }

    // MARK: - Moves

    private func tapSquare(_ square: ChessSquare) {
        guard isMyTurn, !isFinished, !submitting else { return }
        moveError = nil
        // Tapping one of my own pieces selects it (and shows its
        // legal moves). Tapping elsewhere with a piece selected
        // attempts that move.
        if let piece = position.piece(at: square), piece.color == myColor {
            if selected == square {
                selected = nil
                legalTargets = []
            } else {
                selected = square
                legalTargets = position.legalMoves(from: square)
            }
            return
        }
        guard let from = selected else { return }
        let candidates = legalTargets.filter { $0.to == square }
        guard !candidates.isEmpty else {
            // Not a legal destination — clear the selection.
            selected = nil
            legalTargets = []
            return
        }
        if candidates.count > 1, candidates.first?.promotion != nil {
            // A pawn promotion: ask which piece (the engine lists
            // all four promotions for the same destination).
            promotionPending = ChessMove(from: from, to: square)
            return
        }
        sendMove(candidates[0])
    }

    private func confirmPromotion(_ kind: ChessPieceKind) {
        guard let pending = promotionPending else { return }
        promotionPending = nil
        let move = ChessMove(from: pending.from, to: pending.to, promotion: kind)
        sendMove(move)
    }

    private func sendMove(_ move: ChessMove) {
        selected = nil
        legalTargets = []
        submitting = true
        Task {
            do {
                let updated = try await FriendGamesAPI.move(childId: childId, gameId: currentGame.id, uci: move.uci)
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
                // illegal after all — reload the true position.
                moveError = (error as? AuthError)?.message ?? "That move didn't go through."
                await refresh()
            }
        }
    }

    /// Capture check, same as solo: a piece on the destination
    /// square, or a pawn moving diagonally onto an empty square
    /// (en passant). Read against the position BEFORE the move.
    private func isCapture(_ move: ChessMove) -> Bool {
        let target = position.piece(at: move.to)
        let mover = position.piece(at: move.from)
        let enPassant = mover?.kind == .pawn
            && move.from.file != move.to.file
            && target == nil
        return target != nil || enPassant
    }

    private func applyServerGame(_ updated: FriendGame) {
        // Work out the move sound BEFORE replacing the position:
        // the capture check reads the board the move came from.
        var playedMove: ChessMove?
        var playedUci: String?
        var wasCapture = false
        // Whether the game was already finished before this update —
        // only claim + refresh the hub on the transition (audit R9).
        let wasFinished = isFinished
        if let moves = updated.state?.moves, let last = moves.last, last.count >= 4 {
            let mv = ChessMove(
                from: ChessSquare(algebraic: String(last.prefix(2))) ?? ChessSquare(file: 0, rank: 0),
                to: ChessSquare(algebraic: String(last.dropFirst(2).prefix(2))) ?? ChessSquare(file: 0, rank: 0))
            playedMove = mv
            playedUci = last
            wasCapture = isCapture(mv)
        }
        currentGame = updated
        if let fen = updated.state?.fen {
            position = ChessPosition(fen: fen)
        }
        if let mv = playedMove {
            lastMove = mv
        }
        if isFinished {
            stopPoll()
            if !sfxEndPlayed {
                sfxEndPlayed = true
                music.sfxEnd(win: currentGame.winner == "me" ? true : currentGame.winner == "draw" ? nil : false)
            }
            if !wasFinished {
                // The opponent ended the game while we were polling
                // (checkmate / resign) — claim the reward and refresh
                // the hub now, so the win moment shows the XP and
                // the hub row isn't stale until a manual refresh.
                Task {
                    _ = await FriendGamesAPI.claimRewards(childId: childId)
                    onDone()
                }
            }
        } else if let uci = playedUci, uci != lastSfxUci {
            lastSfxUci = uci
            if wasCapture { music.sfxCapture() } else { music.sfxMove() }
            if position.isInCheck(position.turn) { music.sfxCheck() }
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

    // MARK: - Polling for the opponent's move

    /// The website's poll governor (friends.js): first 10 minutes
    /// every 8s, minutes 10–60 every ~32s, after an hour it stops
    /// and offers a tap to resume. A hidden tab never fetches — in
    /// the app that means the timer stops when the view disappears.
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
            let before = position.fen()
            await refresh()
            if position.fen() != before {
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
}
