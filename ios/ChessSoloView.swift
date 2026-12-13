import SwiftUI

/// Chess, solo — you (White) against the computer, or two players
/// sharing one phone. Copied from the website's chess.html.
///
/// Two screens, in the order Som asked for (2026-12-03): the mode
/// picker shows FIRST, and only once you pick a mode do you get
/// into the game — where the board takes the whole screen.
///
/// - Setup: three big mode cards — 👥 2 Players (pass and play),
///   🤖 vs Computer · Easy (1 ply), 🤖 vs Computer · Medium (2) —
///   plus the board-theme + piece-set pickers, so the board is
///   dressed before you start. Tapping a card starts the game.
/// - Game: the board fills the screen, nearly edge to edge, with
///   the pieces scaled to the squares. Just a compact top bar
///   (back to Modes, the turn, Flip, music, sounds), the captured
///   strips, and the turn line. Nothing else competes with it.
/// - In 2-player both sides are human — tap a piece of the colour
///   whose turn it is. The board does NOT auto-flip; the ⇅ Flip
///   button turns it round for the player at the other end, like
///   the web. 2-player is just for fun — no XP, so nobody farms
///   the board with a friend as a punching bag (same rule as the
///   web's chess + Bagh-Chal 2-player).
/// - Themes (the web's board-theme + piece-set pickers, independent
///   choices): 4 board themes (Classic, Crimson, Forest, Midnight)
///   and 4 piece sets (Classic/Cburnett, Merida, Alpha, Pirouetti).
///   The piece art is the website's SVG artwork, bundled as PNGs.
///   Until the art is bundled the board falls back to the Unicode
///   glyphs, so it always renders.
/// - Music + sounds (the web's 🎵/🔊 toggles): a gentle pentatonic
///   loop over a low drone, plus a thock on moves, a lower thock on
///   captures, a two-note chime on check, and a win/lose/draw
///   phrase at the end — all synthesized in-app (ChessMusic).
/// - Captured pieces (the web's updateCaptured): a strip on each
///   side of the board shows what that side has taken, highest
///   value first, with a +N for the side ahead on material.
///
/// Rates are the website's (Phase 1 economy, approved 2026-12-02):
/// win +10 XP / finish +2 XP, max 3 paid games/day — vs the
/// computer only. You always play White against the computer.
struct ChessSoloView: View {
    let pack: ContentPack?

    @AppStorage("ghar.xp.total") private var totalXP = 0
    @AppStorage(ChessThemeStore.themeKey) private var boardThemeRaw = "classic"
    @AppStorage(ChessThemeStore.pieceSetKey) private var pieceSetRaw = "classic"
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var music = ChessMusic()
    @ObservedObject private var sharePlay = ChessSharePlayManager.shared

    @State private var position = ChessPosition(fen: ChessPosition.startFEN)
    @State private var selected: ChessSquare?
    @State private var legalTargets: [ChessMove] = []
    @State private var lastMove: ChessMove?
    /// 0 = 2 Players, 1 = vs Computer Easy, 2 = vs Computer Medium.
    @State private var mode = 1
    @State private var orientation: ChessColor = .white
    @State private var aiThinking = false
    @State private var resultLine: String?
    @State private var xpPaid = 0
    @State private var errorMessage: String?
    @State private var promoteCandidates: [ChessMove] = []
    @State private var showPromotion = false
    @State private var showThemes = false
    /// False until a mode is picked — the picker shows first, and
    /// only then do you get into the game (Som, 2026-12-03).
    @State private var gameStarted = false
    @State private var gameGen = 0

    private var twoPlayer: Bool { mode == 0 }
    private var difficulty: Int { mode == 2 ? 2 : 1 }

    private func nepaliPieceInfo(_ kind: ChessPieceKind) -> (clip: String, ne: String, rom: String, en: String) {
        switch kind {
        case .king: return ("chess_raja", "राजा", "Raja", "King")
        case .queen: return ("chess_rani", "रानी", "Rani", "Queen")
        case .rook: return ("chess_hatti", "हात्ती", "Hatti", "Rook")
        case .bishop: return ("chess_unt", "ऊँट", "Unt", "Bishop")
        case .knight: return ("chess_ghoda", "घोडा", "Ghoda", "Knight")
        case .pawn: return ("chess_sipahi", "सिपाही", "Sipahi", "Pawn")
        }
    }

    private var selectedNepaliPiece: (clip: String, ne: String, rom: String, en: String)? {
        guard let sq = selected, let piece = position.board[sq.rank][sq.file] else { return nil }
        return nepaliPieceInfo(piece.kind)
    }

    private var boardTheme: ChessBoardTheme {
        ChessBoardTheme(rawValue: boardThemeRaw) ?? .classic
    }
    private var pieceSet: ChessPieceSet {
        ChessPieceSet(rawValue: pieceSetRaw) ?? .classic
    }

    private var isFinished: Bool {
        position.isCheckmate() || position.isStalemate() || position.halfmove >= 100
    }

    /// Rank order for the current orientation (the web's `orientation`:
    /// White at the bottom = rank 8 at the top; Black at the bottom =
    /// rank 1 at the top).
    private var displayRanks: [Int] {
        orientation == .white ? Array((0...7).reversed()) : Array(0...7)
    }

    private var displayFiles: [Int] {
        orientation == .white ? Array(0...7) : Array((0...7).reversed())
    }

    /// The colour at the top of the board right now (swaps on Flip).
    private var topColor: ChessColor { orientation == .white ? .black : .white }
    private var bottomColor: ChessColor { orientation == .white ? .white : .black }

    /// The turn line: 2-player names the colour (the web's "White
    /// to move"); vs-computer names you / the computer.
    private var turnText: String {
        if twoPlayer {
            position.turn == .white ? "⚪ White to move" : "⚫ Black to move"
        } else {
            position.turn == .white ? "Your move (White)" : "Computer's move (Black)"
        }
    }

    // MARK: - Captured pieces (the web's updateCaptured)

    /// What `color` has taken, highest value first (queen, rook,
    /// bishop, knight, pawn). Counted from the board against the
    /// starting set. Promotion-aware: a pawn that promoted is not
    /// a capture — the extra non-pawn pieces came from promotions,
    /// so they reduce the pawn count.
    private func capturedPieces(by color: ChessColor) -> [ChessPieceKind] {
        let victim: ChessColor = color == .white ? .black : .white
        var onBoard: [ChessPieceKind: Int] = [:]
        for rank in 0..<8 {
            for file in 0..<8 {
                if let p = position.board[rank][file], p.color == victim {
                    onBoard[p.kind, default: 0] += 1
                }
            }
        }
        let start: [ChessPieceKind: Int] = [.pawn: 8, .knight: 2, .bishop: 2,
                                             .rook: 2, .queen: 1, .king: 1]
        let promoted = [ChessPieceKind.queen, .rook, .bishop, .knight].reduce(0) { sum, kind in
            sum + max(0, (onBoard[kind] ?? 0) - (start[kind] ?? 0))
        }
        var out: [ChessPieceKind] = []
        for kind in [ChessPieceKind.queen, .rook, .bishop, .knight, .pawn] {
            var lost = (start[kind] ?? 0) - (onBoard[kind] ?? 0)
            if kind == .pawn { lost -= promoted }
            for _ in 0..<max(0, lost) { out.append(kind) }
        }
        return out
    }

    /// Material lead, in pawns (pawn 1, knight/bishop 3, rook 5,
    /// queen 9). Positive = White is ahead.
    private var materialDiff: Int {
        let val: [ChessPieceKind: Int] = [.pawn: 1, .knight: 3, .bishop: 3,
                                           .rook: 5, .queen: 9, .king: 0]
        var w = 0, b = 0
        for rank in 0..<8 {
            for file in 0..<8 {
                if let p = position.board[rank][file] {
                    if p.color == .white { w += val[p.kind] ?? 0 }
                    else { b += val[p.kind] ?? 0 }
                }
            }
        }
        return w - b
    }

    /// The +N for `color`'s strip (0 when that side is not ahead).
    private func materialAdvantage(for color: ChessColor) -> Int {
        color == .white ? max(0, materialDiff) : max(0, -materialDiff)
    }

    /// One captured-pieces strip: what `color` has taken, plus a +N
    /// when that side is ahead on material. Hidden while nothing has
    /// been taken yet, so the board gets the room at the start.
    @ViewBuilder
    private func capturedStrip(for color: ChessColor) -> some View {
        let pieces = capturedPieces(by: color)
        let advantage = materialAdvantage(for: color)
        if !pieces.isEmpty || advantage > 0 {
            HStack(spacing: 4) {
                Text("Captured:")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(color == .white ? "⚪" : "⚫").font(.caption)
                ForEach(pieces.indices, id: \.self) { i in
                    ChessPieceArt(piece: ChessPiece(kind: pieces[i], color: color == .white ? .black : .white),
                                  set: pieceSet, size: 20)
                }
                if advantage > 0 {
                    Text("+\(advantage)").font(.caption).bold()
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 8)
        }
    }

    var body: some View {
        NavigationStack {
            if gameStarted {
                gameView
            } else {
                setupView
            }
        }
        .onAppear { music.start() }
        .onAppear {
            sharePlay.isGameVisible = true
            sharePlay.onRemotePosition = { fen, isReset in
                // Cancel any in-flight AI turn / promotion prompt so nothing
                // applies a stale or unbroadcast move to the shared board.
                gameGen += 1
                aiThinking = false
                showPromotion = false
                promoteCandidates = []
                mode = 0
                gameStarted = true
                if isReset {
                    newGame(broadcast: false)
                } else {
                    position = ChessPosition(fen: fen)
                    selected = nil
                    legalTargets = []
                    lastMove = nil
                    resultLine = nil
                    music.sfxMove()
                    checkEnd()
                }
            }
            sharePlay.listen()
        }
        .onDisappear {
            music.stop()
            sharePlay.teardown()
        }
        .onChange(of: scenePhase) { _, newPhase in
            // Like the web parking its music while the tab is
            // hidden: stop in the background, resume on return.
            if newPhase == .background { music.stop() }
            else if newPhase == .active { music.start() }
        }
        .alert("Promote to", isPresented: $showPromotion) {
            ForEach(promoteCandidates, id: \.uci) { move in
                Button(move.promotion.map { promoName($0) } ?? "Queen") {
                    makeMove(move)
                }
            }
            Button("Cancel", role: .cancel) { }
        }
    }

    // MARK: - Setup: the picker shows first

    private var setupView: some View {
        VStack(spacing: 20) {
            Text("♟️ Chess")
                .font(.largeTitle).bold()
            Text("Choose how to play")
                .font(.headline)
                .foregroundStyle(.secondary)

            VStack(spacing: 12) {
                modeCard(icon: "👥", title: "2 Players",
                         subtitle: "Pass and play with a friend · no XP, just for fun", mode: 0)
                modeCard(icon: "🤖", title: "Easy",
                         subtitle: "Vs the computer · a gentle game", mode: 1)
                modeCard(icon: "🤖", title: "Medium",
                         subtitle: "Vs the computer · a tougher game", mode: 2)
            }

            // Board themes + piece sets (the web's pickers) — dress
            // the board before you start.
            DisclosureGroup("🎨 Board & pieces", isExpanded: $showThemes) {
                VStack(alignment: .leading, spacing: 10) {
                    ChessBoardThemePicker(theme: Binding(
                        get: { boardTheme },
                        set: { ChessThemeStore.boardTheme = $0; boardThemeRaw = $0.rawValue }
                    ))
                    ChessPieceSetPicker(pieceSet: Binding(
                        get: { pieceSet },
                        set: { ChessThemeStore.pieceSet = $0; pieceSetRaw = $0.rawValue }
                    ))
                }
                .padding(.top, 6)
            }
            .padding(.horizontal)

            HStack(spacing: 12) {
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
            .font(.caption)

            if !music.statusLine.isEmpty {
                Text(music.statusLine).foregroundStyle(.red).font(.caption)
            }
            Spacer()
        }
        .padding()
        .navigationTitle("Chess")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") { dismiss() }
            }
        }
    }

    /// One mode card: tapping it picks the mode and gets you into
    /// the game straight away.
    private func modeCard(icon: String, title: String, subtitle: String, mode: Int) -> some View {
        Button {
            self.mode = mode
            newGame()
            gameStarted = true
        } label: {
            HStack(spacing: 12) {
                Text(icon).font(.largeTitle)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding()
            .background(Color.orange.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Game: the board takes the screen

    private var gameView: some View {
        VStack(spacing: 8) {
            // Compact top bar: back to the picker, the turn, Flip,
            // music, sounds. Nothing else competes with the board.
            HStack(spacing: 8) {
                Button("‹ Modes") {
                    sharePlay.leave()
                    newGame()
                    gameStarted = false
                }
                .buttonStyle(.bordered)
                .font(.caption)
                Spacer()
                Text(turnText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    music.musicOn.toggle()
                    if music.musicOn { music.start() } else { music.stop() }
                } label: {
                    Image(systemName: "music.note")
                        .opacity(music.musicOn ? 1 : 0.35)
                }
                .buttonStyle(.bordered)
                .font(.caption)
                Button {
                    music.sfxOn.toggle()
                } label: {
                    Image(systemName: music.sfxOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .opacity(music.sfxOn ? 1 : 0.35)
                }
                .buttonStyle(.bordered)
                .font(.caption)
                Button("⇅ Flip") { orientation = orientation.opposite }
                    .buttonStyle(.bordered)
                    .font(.caption)
                Button {
                    if sharePlay.isConnected {
                        sharePlay.leave()
                    } else {
                        gameGen += 1
                        aiThinking = false
                        showPromotion = false
                        mode = 0
                        sharePlay.startSharePlay()
                    }
                } label: {
                    Image(systemName: sharePlay.isConnected ? "video.fill" : "shareplay")
                }
                .buttonStyle(.bordered)
                .tint(sharePlay.isConnected ? .green : .blue)
                .font(.caption)
            }
            .padding(.horizontal, 8)
            if let spMsg = sharePlay.infoMessage {
                Text(spMsg)
                    .font(.caption2)
                    .foregroundStyle(sharePlay.isConnected ? .green : .secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            if let resultLine {
                Text(resultLine)
                    .font(.headline)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                if xpPaid > 0 {
                    Text("⭐ +\(xpPaid) XP")
                        .font(.headline)
                        .foregroundStyle(.orange)
                } else if isFinished && twoPlayer {
                    Text("Just for fun — no XP in 2-player 🤝")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if isFinished {
                    Text("Daily limit reached — more XP tomorrow!")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                // Rematch in the same mode — straight back into
                // the board, no picker. (‹ Modes changes the mode.)
                Button("🔄 New game") { newGame() }
                    .buttonStyle(.borderedProminent)
            } else if aiThinking {
                Text("🤖 Computer is thinking…")
                    .foregroundStyle(.secondary)
            } else if position.isInCheck(position.turn) {
                Text("⚠️ चेक! · Check!")
                    .font(.headline)
                    .foregroundStyle(.red)
            } else if let info = selectedNepaliPiece {
                Button {
                    GameVoice.play(clip: info.clip, nepali: info.ne, romanized: info.rom)
                } label: {
                    Label("🇳🇵 \(info.ne) · \(info.rom) (\(info.en))", systemImage: "speaker.wave.2.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.14))
                        .foregroundStyle(.orange)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            // What the top player has taken.
            capturedStrip(for: topColor)

            // The board — the whole screen, edge to edge, pieces
            // scaled to the squares.
            GeometryReader { geo in
                let side = min(geo.size.width, geo.size.height)
                let grid = side - 12
                let sq = grid / 8
                VStack(spacing: 0) {
                    ForEach(displayRanks, id: \.self) { rank in
                        HStack(spacing: 0) {
                            ForEach(displayFiles, id: \.self) { file in
                                let square = ChessSquare(file: file, rank: rank)
                                let piece = position.board[rank][file]
                                let isLight = (rank + file) % 2 == 1
                                let isSelected = selected == square
                                let isLastMove = lastMove?.from == square || lastMove?.to == square
                                let isTarget = legalTargets.contains { $0.to == square }
                                let isCapture = isTarget && piece != nil
                                let kingInCheck = piece?.kind == .king
                                    && piece?.color == position.turn
                                    && position.isInCheck(position.turn)
                                ZStack {
                                    Rectangle()
                                        .fill(isSelected ? Color.yellow.opacity(0.7)
                                              : isLastMove ? Color.yellow.opacity(0.35)
                                              : kingInCheck ? Color.red.opacity(0.5)
                                              : isLight ? boardTheme.sqLight
                                              : boardTheme.sqDark)
                                    if let piece {
                                        ChessPieceArt(piece: piece, set: pieceSet, size: sq * 0.88)
                                    }
                                    if isTarget && !isCapture {
                                        Circle()
                                            .fill(Color.black.opacity(0.3))
                                            .frame(width: sq * 0.3, height: sq * 0.3)
                                    }
                                    if isCapture {
                                        Circle()
                                            .stroke(Color.red.opacity(0.7), lineWidth: max(2, sq * 0.07))
                                            .frame(width: sq * 0.92, height: sq * 0.92)
                                    }
                                }
                                .frame(width: sq, height: sq)
                                .contentShape(Rectangle())
                                .onTapGesture { tap(square) }
                            }
                        }
                    }
                }
                .frame(width: grid, height: grid)
                .padding(6)
                .background(
                    LinearGradient(colors: boardTheme.frameStops,
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(boardTheme.frameBorder, lineWidth: 2))
                .frame(width: side, height: side)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .aspectRatio(1, contentMode: .fit)
            .padding(.horizontal, 4)

            // What the bottom player has taken — hugs right below the board.
            capturedStrip(for: bottomColor)

            Spacer(minLength: 0)

            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).font(.caption)
            }
            if !music.statusLine.isEmpty {
                Text(music.statusLine).foregroundStyle(.red).font(.caption)
            }
        }
        .navigationTitle(twoPlayer ? "Chess · 2 Players" : "Chess vs Computer")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") { dismiss() }
            }
        }
    }

    private func promoName(_ kind: ChessPieceKind) -> String {
        switch kind {
        case .queen: return "Queen"
        case .rook: return "Rook"
        case .bishop: return "Bishop"
        case .knight: return "Knight"
        case .pawn, .king: return "Queen"
        }
    }

    private func newGame(broadcast: Bool = true) {
        gameGen += 1
        position = ChessPosition(fen: ChessPosition.startFEN)
        selected = nil
        legalTargets = []
        lastMove = nil
        resultLine = nil
        xpPaid = 0
        errorMessage = nil
        aiThinking = false
        if broadcast && sharePlay.isConnected {
            sharePlay.sendPosition(fen: position.fen(), isReset: true)
        }
    }

    private func tap(_ square: ChessSquare) {
        guard !isFinished, !aiThinking else { return }
        // 2-player: either colour may move on its turn. Vs the
        // computer: only White (you) — Black is the computer.
        // SharePlay: host is White, guest is Black — your phone can
        // only move your own colour. Local 2-player: either colour.
        let myTurn = sharePlay.isConnected
            ? position.turn == (sharePlay.isInitiator ? .white : .black)
            : (twoPlayer ? true : position.turn == .white)
        guard myTurn else { return }
        // Tapped one of the highlighted destinations: move there.
        // (selected is only checked, not read — the move comes from
        // legalTargets — so bind nothing here; the old `if let
        // selected` drew the "never used" warning.)
        if selected != nil, legalTargets.contains(where: { $0.to == square }) {
            let candidates = legalTargets.filter { $0.to == square }
            if candidates.count > 1 {
                // Promotion: let the player pick the piece.
                promoteCandidates = candidates
                showPromotion = true
                return
            }
            makeMove(candidates[0])
            return
        }
        // Tapped my own piece: select it and show its moves.
        // (In 2-player, "my own" is the colour whose turn it is.)
        if let piece = position.board[square.rank][square.file], piece.color == position.turn {
            selected = square
            legalTargets = position.legalMoves(from: square)
        } else {
            selected = nil
            legalTargets = []
        }
    }

    /// Whether `move` takes a piece: the destination holds one, or
    /// it is en passant (a pawn moving diagonally to an empty square).
    private func isCapture(_ move: ChessMove) -> Bool {
        let target = position.board[move.to.rank][move.to.file]
        let mover = position.board[move.from.rank][move.from.file]
        let enPassant = mover?.kind == .pawn
            && move.from.file != move.to.file
            && target == nil
        return target != nil || enPassant
    }

    private func makeMove(_ move: ChessMove) {
        let wasCapture = isCapture(move)
        position = position.applying(move)
        lastMove = move
        selected = nil
        legalTargets = []
        if wasCapture { music.sfxCapture() } else { music.sfxMove() }
        if sharePlay.isConnected {
            sharePlay.sendPosition(fen: position.fen(),
                                   sender: sharePlay.isInitiator ? "white" : "black")
        }
        checkEnd()
        if !isFinished && position.isInCheck(position.turn) {
            music.sfxCheck()
            GameVoice.play(clip: "chess_check", nepali: "चेक", romanized: "check")
        }
        guard !isFinished else { return }
        // 2-player: the other human moves next — no computer reply.
        guard !twoPlayer else { return }
        // Computer's turn (Black) — compute minimax off @MainActor and
        // guard with gameGen so tapping New game / Modes mid-think
        // never applies a stale reply onto a fresh board.
        aiThinking = true
        let depth = difficulty
        let snapshot = position
        let gen = gameGen
        Task.detached(priority: .userInitiated) {
            // A beat so the move lands visibly before the reply.
            try? await Task.sleep(nanoseconds: 350_000_000)
            let reply = ChessAI.bestMove(in: snapshot, depth: depth)
            await MainActor.run {
                guard gen == gameGen else { return }
                aiThinking = false
                guard !isFinished, let reply else { return }
                let aiCapture = isCapture(reply)
                position = position.applying(reply)
                lastMove = reply
                if aiCapture { music.sfxCapture() } else { music.sfxMove() }
                checkEnd()
                if !isFinished && position.isInCheck(position.turn) {
                    music.sfxCheck()
                    GameVoice.play(clip: "chess_check", nepali: "चेक", romanized: "check")
                }
            }
        }
    }

    private func checkEnd() {
        if position.isCheckmate() {
            if twoPlayer {
                // Just for fun: name the winner, no XP.
                resultLine = position.turn == .black
                    ? "🏆 Checkmate — White wins!"
                    : "🏆 Checkmate — Black wins!"
                xpPaid = 0
                music.sfxEnd(win: true)
            } else {
                let iWon = position.turn == .black
                resultLine = iWon ? "🏆 Checkmate — you win!" : "🤖 Checkmate — the computer wins."
                xpPaid = SoloGameRewards.award(game: "chess", xp: iWon ? 10 : 2, maxPaidGames: 3)
                totalXP = UserDefaults.standard.integer(forKey: "ghar.xp.total")
                music.sfxEnd(win: iWon)
            }
        } else if position.isStalemate() {
            resultLine = "🤝 Stalemate — it's a draw."
            xpPaid = twoPlayer ? 0 : SoloGameRewards.award(game: "chess", xp: 2, maxPaidGames: 3)
            if !twoPlayer { totalXP = UserDefaults.standard.integer(forKey: "ghar.xp.total") }
            music.sfxEnd(win: nil)
        } else if position.halfmove >= 100 {
            resultLine = "🤝 Draw — 50 moves without a capture or pawn move."
            xpPaid = twoPlayer ? 0 : SoloGameRewards.award(game: "chess", xp: 2, maxPaidGames: 3)
            if !twoPlayer { totalXP = UserDefaults.standard.integer(forKey: "ghar.xp.total") }
            music.sfxEnd(win: nil)
        }
    }
}
