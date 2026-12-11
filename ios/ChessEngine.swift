import Foundation

/// A small, correct chess engine for the app's friend-game chess board.
///
/// The SERVER (python-chess) is the referee — it validates every move
/// and declares the winner. This engine exists so the board can render
/// any FEN the server sends, highlight legal moves, and reject illegal
/// taps locally instead of round-tripping every tap.
///
/// Rules covered: all piece moves, castling (both sides), en passant,
/// promotion (Q/R/B/N), check, checkmate, stalemate. Draws by
/// fifty-move / threefold / insufficient material are the server's
/// call (python-chess declares them); this engine reports checkmate
/// and stalemate for the UI.
///
/// Board coordinates: file 0 = a … 7 = h; rank 0 = rank 1 (White's
/// back rank) … 7 = rank 8. So board[rank][file], and a1 = (0, 0).
enum ChessColor: Equatable {
    case white, black
    var opposite: ChessColor { self == .white ? .black : .white }
}

enum ChessPieceKind: Equatable {
    case pawn, knight, bishop, rook, queen, king
    /// The FEN letter for this piece (uppercase = White).
    var fenLetter: Character {
        switch self {
        case .pawn: return "P"
        case .knight: return "N"
        case .bishop: return "B"
        case .rook: return "R"
        case .queen: return "Q"
        case .king: return "K"
        }
    }
    /// The UCI promotion letter (lowercase).
    var uciLetter: Character {
        switch self {
        case .queen: return "q"
        case .rook: return "r"
        case .bishop: return "b"
        case .knight: return "n"
        case .pawn, .king: return "q" // never used — a pawn/king can't promote
        }
    }
}

struct ChessPiece: Equatable {
    let kind: ChessPieceKind
    let color: ChessColor

    /// The single-character glyph used on the board.
    var glyph: String {
        switch (kind, color) {
        case (.king, .white): return "♔"
        case (.queen, .white): return "♕"
        case (.rook, .white): return "♖"
        case (.bishop, .white): return "♗"
        case (.knight, .white): return "♘"
        case (.pawn, .white): return "♙"
        case (.king, .black): return "♚"
        case (.queen, .black): return "♛"
        case (.rook, .black): return "♜"
        case (.bishop, .black): return "♝"
        case (.knight, .black): return "♞"
        case (.pawn, .black): return "♟"
        }
    }
}

struct ChessSquare: Equatable, Hashable {
    let file: Int // 0 = a … 7 = h
    let rank: Int // 0 = rank 1 … 7 = rank 8

    var algebraic: String {
        let fileChar = Character(UnicodeScalar(97 + file)!)
        return "\(fileChar)\(rank + 1)"
    }

    init(file: Int, rank: Int) {
        self.file = file
        self.rank = rank
    }

    init?(algebraic: String) {
        guard algebraic.count == 2 else { return nil }
        let chars = Array(algebraic)
        guard let fileScalar = chars[0].unicodeScalars.first,
              fileScalar.value >= 97 && fileScalar.value <= 104,
              let rankValue = Int(String(chars[1])), (1...8).contains(rankValue) else {
            return nil
        }
        self.file = Int(fileScalar.value) - 97
        self.rank = rankValue - 1
    }

    var isValid: Bool { (0...7).contains(file) && (0...7).contains(rank) }
}

struct ChessMove: Equatable {
    let from: ChessSquare
    let to: ChessSquare
    /// Set when a pawn promotes (queen/rook/bishop/knight).
    let promotion: ChessPieceKind?

    /// UCI, e.g. "e2e4" or "e7e8q".
    var uci: String {
        from.algebraic + to.algebraic + (promotion.map { String($0.uciLetter) } ?? "")
    }

    init(from: ChessSquare, to: ChessSquare, promotion: ChessPieceKind? = nil) {
        self.from = from
        self.to = to
        self.promotion = promotion
    }
}

struct ChessPosition {
    /// board[rank][file]; rank 0 = White's back rank.
    var board: [[ChessPiece?]]
    var turn: ChessColor
    /// Castling rights, as the FEN field (e.g. "KQkq", "-").
    var castling: String
    /// The en-passant target square (the square behind a pawn that
    /// just double-moved), or nil.
    var enPassant: ChessSquare?
    var halfmove: Int
    var fullmove: Int

    static let startFEN = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"

    init(fen: String) {
        // A bad FEN falls back to the start position rather than
        // crashing the board.
        let fields = fen.split(separator: " ").map(String.init)
        guard fields.count >= 4 else {
            self = ChessPosition(fen: ChessPosition.startFEN)
            return
        }
        var board = [[ChessPiece?]](repeating: [ChessPiece?](repeating: nil, count: 8), count: 8)
        let rows = fields[0].split(separator: "/")
        guard rows.count == 8 else {
            self = ChessPosition(fen: ChessPosition.startFEN)
            return
        }
        var ok = true
        for (rowIndex, row) in rows.enumerated() {
            // FEN lists rank 8 first; rank 8 = index 7.
            let rank = 7 - rowIndex
            var file = 0
            for ch in row {
                if let empty = ch.wholeNumberValue {
                    file += empty
                } else {
                    guard file < 8 else { ok = false; break }
                    let color: ChessColor = ch.isUppercase ? .white : .black
                    let kind: ChessPieceKind
                    switch ch.uppercased() {
                    case "P": kind = .pawn
                    case "N": kind = .knight
                    case "B": kind = .bishop
                    case "R": kind = .rook
                    case "Q": kind = .queen
                    case "K": kind = .king
                    default: ok = false; kind = .pawn
                    }
                    board[rank][file] = ChessPiece(kind: kind, color: color)
                    file += 1
                }
            }
            if file != 8 { ok = false }
        }
        guard ok else {
            self = ChessPosition(fen: ChessPosition.startFEN)
            return
        }
        self.board = board
        self.turn = fields[1] == "b" ? .black : .white
        self.castling = fields[2]
        self.enPassant = fields[3] == "-" ? nil : ChessSquare(algebraic: fields[3])
        self.halfmove = fields.count > 4 ? (Int(fields[4]) ?? 0) : 0
        self.fullmove = fields.count > 5 ? (Int(fields[5]) ?? 1) : 1
    }

    private init(board: [[ChessPiece?]], turn: ChessColor, castling: String,
                 enPassant: ChessSquare?, halfmove: Int, fullmove: Int) {
        self.board = board
        self.turn = turn
        self.castling = castling
        self.enPassant = enPassant
        self.halfmove = halfmove
        self.fullmove = fullmove
    }

    func fen() -> String {
        var rows: [String] = []
        for rank in (0...7).reversed() {
            var row = ""
            var empty = 0
            for file in 0...7 {
                if let piece = board[rank][file] {
                    if empty > 0 { row += "\(empty)"; empty = 0 }
                    let letter = piece.kind.fenLetter
                    row += String(piece.color == .white ? letter : Character(letter.lowercased()))
                } else {
                    empty += 1
                }
            }
            if empty > 0 { row += "\(empty)" }
            rows.append(row)
        }
        let side = turn == .white ? "w" : "b"
        let ep = enPassant?.algebraic ?? "-"
        return rows.joined(separator: "/") + " \(side) \(castling) \(ep) \(halfmove) \(fullmove)"
    }

    func piece(at square: ChessSquare) -> ChessPiece? {
        guard square.isValid else { return nil }
        return board[square.rank][square.file]
    }

    // MARK: - Attack detection

    /// Is `square` attacked by any piece of `color`?
    func isAttacked(_ square: ChessSquare, by color: ChessColor) -> Bool {
        // Pawn attacks.
        let pawnRank = square.rank + (color == .white ? -1 : 1)
        for df in [-1, 1] {
            let s = ChessSquare(file: square.file + df, rank: pawnRank)
            if s.isValid, let p = piece(at: s), p.kind == .pawn, p.color == color {
                return true
            }
        }
        // Knight attacks.
        for (df, dr) in [(-2, -1), (-2, 1), (-1, -2), (-1, 2), (1, -2), (1, 2), (2, -1), (2, 1)] {
            let s = ChessSquare(file: square.file + df, rank: square.rank + dr)
            if s.isValid, let p = piece(at: s), p.kind == .knight, p.color == color {
                return true
            }
        }
        // King attacks.
        for df in -1...1 {
            for dr in -1...1 {
                if df == 0 && dr == 0 { continue }
                let s = ChessSquare(file: square.file + df, rank: square.rank + dr)
                if s.isValid, let p = piece(at: s), p.kind == .king, p.color == color {
                    return true
                }
            }
        }
        // Sliding attacks: diagonals (bishop/queen) and lines (rook/queen).
        let diagonals = [(-1, -1), (-1, 1), (1, -1), (1, 1)]
        for (df, dr) in diagonals {
            var f = square.file + df
            var r = square.rank + dr
            while (0...7).contains(f) && (0...7).contains(r) {
                if let p = piece(at: ChessSquare(file: f, rank: r)) {
                    if p.color == color && (p.kind == .bishop || p.kind == .queen) {
                        return true
                    }
                    break
                }
                f += df; r += dr
            }
        }
        let lines = [(-1, 0), (1, 0), (0, -1), (0, 1)]
        for (df, dr) in lines {
            var f = square.file + df
            var r = square.rank + dr
            while (0...7).contains(f) && (0...7).contains(r) {
                if let p = piece(at: ChessSquare(file: f, rank: r)) {
                    if p.color == color && (p.kind == .rook || p.kind == .queen) {
                        return true
                    }
                    break
                }
                f += df; r += dr
            }
        }
        return false
    }

    func kingSquare(of color: ChessColor) -> ChessSquare? {
        for rank in 0...7 {
            for file in 0...7 {
                if let p = board[rank][file], p.kind == .king, p.color == color {
                    return ChessSquare(file: file, rank: rank)
                }
            }
        }
        return nil
    }

    func isInCheck(_ color: ChessColor) -> Bool {
        guard let king = kingSquare(of: color) else { return false }
        return isAttacked(king, by: color.opposite)
    }

    // MARK: - Move generation

    /// All legal moves for the side to move.
    func legalMoves() -> [ChessMove] {
        var moves: [ChessMove] = []
        for rank in 0...7 {
            for file in 0...7 {
                let from = ChessSquare(file: file, rank: rank)
                guard let piece = piece(at: from), piece.color == turn else { continue }
                moves += pseudoLegalMoves(from: from, piece: piece)
            }
        }
        // A move is legal only if it doesn't leave our own king in check.
        return moves.filter { move in
            let next = applying(move)
            return !next.isInCheck(turn)
        }
    }

    /// Legal moves starting from one square (for tap-to-move highlights).
    func legalMoves(from square: ChessSquare) -> [ChessMove] {
        guard let piece = piece(at: square), piece.color == turn else { return [] }
        return pseudoLegalMoves(from: square, piece: piece).filter { move in
            !applying(move).isInCheck(turn)
        }
    }

    private func pseudoLegalMoves(from square: ChessSquare, piece: ChessPiece) -> [ChessMove] {
        switch piece.kind {
        case .pawn: return pawnMoves(from: square, color: piece.color)
        case .knight: return knightMoves(from: square, color: piece.color)
        case .bishop: return slidingMoves(from: square, color: piece.color, directions: [(-1, -1), (-1, 1), (1, -1), (1, 1)])
        case .rook: return slidingMoves(from: square, color: piece.color, directions: [(-1, 0), (1, 0), (0, -1), (0, 1)])
        case .queen: return slidingMoves(from: square, color: piece.color, directions: [(-1, -1), (-1, 1), (1, -1), (1, 1), (-1, 0), (1, 0), (0, -1), (0, 1)])
        case .king: return kingMoves(from: square, color: piece.color)
        }
    }

    private func pawnMoves(from square: ChessSquare, color: ChessColor) -> [ChessMove] {
        var moves: [ChessMove] = []
        let dir = color == .white ? 1 : -1
        let startRank = color == .white ? 1 : 6
        let lastRank = color == .white ? 7 : 0
        let one = ChessSquare(file: square.file, rank: square.rank + dir)
        // Single push.
        if one.isValid && piece(at: one) == nil {
            if one.rank == lastRank {
                for promo in [ChessPieceKind.queen, .rook, .bishop, .knight] {
                    moves.append(ChessMove(from: square, to: one, promotion: promo))
                }
            } else {
                moves.append(ChessMove(from: square, to: one))
                // Double push from the start rank.
                let two = ChessSquare(file: square.file, rank: square.rank + 2 * dir)
                if square.rank == startRank && two.isValid && piece(at: two) == nil {
                    moves.append(ChessMove(from: square, to: two))
                }
            }
        }
        // Captures (including en passant) and capture-promotions.
        for df in [-1, 1] {
            let target = ChessSquare(file: square.file + df, rank: square.rank + dir)
            guard target.isValid else { continue }
            if let victim = piece(at: target), victim.color != color {
                if target.rank == lastRank {
                    for promo in [ChessPieceKind.queen, .rook, .bishop, .knight] {
                        moves.append(ChessMove(from: square, to: target, promotion: promo))
                    }
                } else {
                    moves.append(ChessMove(from: square, to: target))
                }
            } else if target == enPassant {
                // En passant: the captured pawn sits beside us, on our rank.
                moves.append(ChessMove(from: square, to: target))
            }
        }
        return moves
    }

    private func knightMoves(from square: ChessSquare, color: ChessColor) -> [ChessMove] {
        var moves: [ChessMove] = []
        for (df, dr) in [(-2, -1), (-2, 1), (-1, -2), (-1, 2), (1, -2), (1, 2), (2, -1), (2, 1)] {
            let to = ChessSquare(file: square.file + df, rank: square.rank + dr)
            guard to.isValid else { continue }
            if let p = piece(at: to), p.color == color { continue }
            moves.append(ChessMove(from: square, to: to))
        }
        return moves
    }

    private func slidingMoves(from square: ChessSquare, color: ChessColor, directions: [(Int, Int)]) -> [ChessMove] {
        var moves: [ChessMove] = []
        for (df, dr) in directions {
            var f = square.file + df
            var r = square.rank + dr
            while (0...7).contains(f) && (0...7).contains(r) {
                let to = ChessSquare(file: f, rank: r)
                if let p = piece(at: to) {
                    if p.color != color {
                        moves.append(ChessMove(from: square, to: to))
                    }
                    break
                }
                moves.append(ChessMove(from: square, to: to))
                f += df; r += dr
            }
        }
        return moves
    }

    private func kingMoves(from square: ChessSquare, color: ChessColor) -> [ChessMove] {
        var moves: [ChessMove] = []
        for df in -1...1 {
            for dr in -1...1 {
                if df == 0 && dr == 0 { continue }
                let to = ChessSquare(file: square.file + df, rank: square.rank + dr)
                guard to.isValid else { continue }
                if let p = piece(at: to), p.color == color { continue }
                moves.append(ChessMove(from: square, to: to))
            }
        }
        // Castling. The king may not castle out of, through, or into
        // check, and the squares between must be empty.
        let backRank = color == .white ? 0 : 7
        let kingHome = ChessSquare(file: 4, rank: backRank)
        guard square == kingHome, !isInCheck(color) else { return moves }
        let kingsideRight = color == .white ? castling.contains("K") : castling.contains("k")
        let queensideRight = color == .white ? castling.contains("Q") : castling.contains("q")
        if kingsideRight {
            let f = ChessSquare(file: 5, rank: backRank)
            let g = ChessSquare(file: 6, rank: backRank)
            let rookSquare = ChessSquare(file: 7, rank: backRank)
            if piece(at: f) == nil, piece(at: g) == nil,
               piece(at: rookSquare)?.kind == .rook, piece(at: rookSquare)?.color == color,
               !isAttacked(f, by: color.opposite), !isAttacked(g, by: color.opposite) {
                moves.append(ChessMove(from: square, to: g))
            }
        }
        if queensideRight {
            let d = ChessSquare(file: 3, rank: backRank)
            let c = ChessSquare(file: 2, rank: backRank)
            let b = ChessSquare(file: 1, rank: backRank)
            let rookSquare = ChessSquare(file: 0, rank: backRank)
            if piece(at: d) == nil, piece(at: c) == nil, piece(at: b) == nil,
               piece(at: rookSquare)?.kind == .rook, piece(at: rookSquare)?.color == color,
               !isAttacked(d, by: color.opposite), !isAttacked(c, by: color.opposite) {
                moves.append(ChessMove(from: square, to: c))
            }
        }
        return moves
    }

    // MARK: - Applying a move

    /// Returns the position after `move` (assumed legal). Handles
    /// castling (moves the rook), en passant (removes the captured
    /// pawn), and promotion (replaces the pawn).
    func applying(_ move: ChessMove) -> ChessPosition {
        var next = self
        guard let piece = next.piece(at: move.from) else { return next }
        let isPawn = piece.kind == .pawn
        let isCapture = next.piece(at: move.to) != nil || (isPawn && move.to == next.enPassant)
        // En passant capture: the victim sits beside us on our rank.
        if isPawn, move.to == next.enPassant, next.piece(at: move.to) == nil {
            let victim = ChessSquare(file: move.to.file, rank: move.from.rank)
            next.board[victim.rank][victim.file] = nil
        }
        next.board[move.from.rank][move.from.file] = nil
        let placed: ChessPiece
        if let promo = move.promotion {
            placed = ChessPiece(kind: promo, color: piece.color)
        } else {
            placed = piece
        }
        next.board[move.to.rank][move.to.file] = placed
        // Castling: the king moved two files — slide the rook.
        if piece.kind == .king, abs(move.to.file - move.from.file) == 2 {
            let backRank = move.from.rank
            if move.to.file == 6 {
                // King-side: rook h-file → f-file.
                next.board[backRank][5] = next.board[backRank][7]
                next.board[backRank][7] = nil
            } else {
                // Queen-side: rook a-file → d-file.
                next.board[backRank][3] = next.board[backRank][0]
                next.board[backRank][0] = nil
            }
        }
        // Update castling rights: a king move drops both rights for
        // that colour; a rook move (or capture) drops its side.
        var rights = next.castling
        if piece.kind == .king {
            if piece.color == .white { rights = rights.replacingOccurrences(of: "K", with: "").replacingOccurrences(of: "Q", with: "") }
            else { rights = rights.replacingOccurrences(of: "k", with: "").replacingOccurrences(of: "q", with: "") }
        }
        if move.from == ChessSquare(file: 7, rank: 0) { rights = rights.replacingOccurrences(of: "K", with: "") }
        if move.from == ChessSquare(file: 0, rank: 0) { rights = rights.replacingOccurrences(of: "Q", with: "") }
        if move.from == ChessSquare(file: 7, rank: 7) { rights = rights.replacingOccurrences(of: "k", with: "") }
        if move.from == ChessSquare(file: 0, rank: 7) { rights = rights.replacingOccurrences(of: "q", with: "") }
        if move.to == ChessSquare(file: 7, rank: 0) { rights = rights.replacingOccurrences(of: "K", with: "") }
        if move.to == ChessSquare(file: 0, rank: 0) { rights = rights.replacingOccurrences(of: "Q", with: "") }
        if move.to == ChessSquare(file: 7, rank: 7) { rights = rights.replacingOccurrences(of: "k", with: "") }
        if move.to == ChessSquare(file: 0, rank: 7) { rights = rights.replacingOccurrences(of: "q", with: "") }
        next.castling = rights.isEmpty ? "-" : rights
        // En passant target: only a pawn's double push sets one.
        if isPawn, abs(move.to.rank - move.from.rank) == 2 {
            next.enPassant = ChessSquare(file: move.from.file, rank: (move.from.rank + move.to.rank) / 2)
        } else {
            next.enPassant = nil
        }
        // Halfmove clock resets on a pawn move or a capture.
        next.halfmove = (isPawn || isCapture) ? 0 : halfmove + 1
        // Fullmove increments after Black's move.
        next.fullmove = turn == .black ? fullmove + 1 : fullmove
        next.turn = turn.opposite
        return next
    }

    // MARK: - Game end

    func isCheckmate() -> Bool {
        isInCheck(turn) && legalMoves().isEmpty
    }

    func isStalemate() -> Bool {
        !isInCheck(turn) && legalMoves().isEmpty
    }
}

/// The computer opponent for solo Chess — the same idea as the
/// website's chess.html AI: a minimax search over legal moves,
/// scored by material. Easy searches 1 ply (it takes what it can
/// grab, but doesn't think ahead); Medium searches 2 plies (it
/// thinks one full move ahead, like the website's Medium).
///
/// Depth 2 is the practical ceiling on a phone without a dedicated
/// search: ~40 legal moves x ~40 replies = ~1,600 positions, each
/// needing a full legal-move generation. It runs in well under a
/// second in Swift. Depth 3 would be ~64,000 and would stutter.
enum ChessAI {
    /// Material values, in centipawns (a pawn = 100). King = 0
    /// (it can't be captured, so it has no exchange value).
    private static func pieceValue(_ kind: ChessPieceKind) -> Int {
        switch kind {
        case .pawn: return 100
        case .knight: return 320
        case .bishop: return 330
        case .rook: return 500
        case .queen: return 900
        case .king: return 0
        }
    }

    /// Static evaluation from `perspective`'s point of view:
    /// my material minus theirs. A checkmate against the side to
    /// move is a huge swing (a win is worth more than any piece).
    static func evaluate(_ position: ChessPosition, for perspective: ChessColor) -> Int {
        if position.isCheckmate() {
            // The side to move is mated. If that's me, terrible;
            // if it's them, wonderful.
            return position.turn == perspective ? -100_000 : 100_000
        }
        if position.isStalemate() { return 0 }
        var score = 0
        for rank in position.board {
            for piece in rank {
                guard let piece else { continue }
                let v = pieceValue(piece.kind)
                score += piece.color == perspective ? v : -v
            }
        }
        return score
    }

    /// Minimax with alpha-beta pruning. Returns the best score the
    /// side to move can force, from `perspective`'s point of view.
    private static func search(_ position: ChessPosition, depth: Int,
                               alpha: Int, beta: Int,
                               perspective: ChessColor) -> Int {
        if depth == 0 || position.isCheckmate() || position.isStalemate() {
            return evaluate(position, for: perspective)
        }
        let maximizing = position.turn == perspective
        var alpha = alpha
        var beta = beta
        var best = maximizing ? Int.min : Int.max
        for move in position.legalMoves() {
            let score = search(position.applying(move), depth: depth - 1,
                               alpha: alpha, beta: beta, perspective: perspective)
            if maximizing {
                best = max(best, score)
                alpha = max(alpha, best)
            } else {
                best = min(best, score)
                beta = min(beta, best)
            }
            if beta <= alpha { break }
        }
        return best
    }

    /// The AI's move for the side to move. `depth` 1 = Easy,
    /// 2 = Medium (mirrors the website). Returns nil only when
    /// there are no legal moves (checkmate/stalemate).
    static func bestMove(in position: ChessPosition, depth: Int) -> ChessMove? {
        let perspective = position.turn
        var bestMove: ChessMove?
        var bestScore = Int.min
        var alpha = Int.min
        for move in position.legalMoves() {
            let score = search(position.applying(move), depth: depth - 1,
                               alpha: alpha, beta: Int.max, perspective: perspective)
            if score > bestScore {
                bestScore = score
                bestMove = move
            }
            alpha = max(alpha, bestScore)
        }
        return bestMove
    }
}
