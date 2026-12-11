import SwiftUI
import UIKit
import AVFoundation

/// Plays bundled game voice clips (`Content/audio/games/<clip>.m4a`) when
/// available, falling back to `NepaliSpeaker` TTS until the recordings are
/// added to `backend/app/static/audio/games/`.
enum GameVoice {
    private static var player: AVPlayer?

    static func play(clip: String, nepali: String, romanized: String) {
        let base = GharAPI.baseURLString.hasSuffix("/")
            ? String(GharAPI.baseURLString.dropLast())
            : GharAPI.baseURLString
        // Prefer .mp3 (what ships in backend/static/audio/games) and only
        // fall back to .m4a, so the dev server never 404s on a missing .m4a.
        let candidates = ["\(base)/audio/games/\(clip).mp3", "\(base)/audio/games/\(clip).m4a"]
        if let url = candidates.compactMap({ URL(string: $0) }).first(where: { !$0.isFileURL || FileManager.default.fileExists(atPath: $0.path) }) {
            DispatchQueue.global(qos: .userInitiated).async {
                let session = AVAudioSession.sharedInstance()
                try? session.setCategory(.playback, mode: .default)
                try? session.setActive(true)
            }
            player?.pause()
            player = AVPlayer(url: url)
            player?.play()
        } else {
            NepaliSpeaker.say(nepali: nepali, romanized: romanized)
        }
    }
}

/// Chess board themes + piece sets — copied from the website's
/// chess.html (CHESS_THEMES + PIECE_SETS, 2026-11-11).
///
/// Board themes and piece sets are INDEPENDENT choices, like the
/// web: a board theme changes the squares, the frame and the piece
/// colours; a piece set changes the piece artwork (the four SVG
/// sets, bundled as PNGs by BundleContent.sh).
///
/// Stored in UserDefaults under the web's own keys
/// (`ghar.chess.theme`, `ghar.chess.pieceset`), so the choice
/// survives restarts and matches the website's localStorage keys.

// NOTE: Color(hex:) already exists in ContentView.swift (the pack's
// "#E53935" helper) — same parsing, same result. Do NOT redeclare it
// here; the themes below just call Color(hex:) and it resolves to
// that one. (A duplicate here broke the build, 2026-12-03.)

// MARK: - Board themes

enum ChessBoardTheme: String, CaseIterable, Identifiable {
    case classic, crimson, forest, midnight

    var id: String { rawValue }

    var name: String {
        switch self {
        case .classic: return "Classic"
        case .crimson: return "Crimson"
        case .forest: return "Forest"
        case .midnight: return "Midnight"
        }
    }

    /// Light-square colour (web `sqLight`).
    var sqLight: Color {
        switch self {
        case .classic: return Color(hex: "#f0d9b5")
        case .crimson: return Color(hex: "#fff3e0")
        case .forest: return Color(hex: "#c8e6c9")
        case .midnight: return Color(hex: "#eceff1")
        }
    }

    /// Dark-square colour (web `sqDark`).
    var sqDark: Color {
        switch self {
        case .classic: return Color(hex: "#b58863")
        case .crimson: return Color(hex: "#d32f2f")
        case .forest: return Color(hex: "#43a047")
        case .midnight: return Color(hex: "#546e7a")
        }
    }

    /// White-piece colour (web `pieceW`).
    var pieceW: Color {
        switch self {
        case .classic: return Color(hex: "#ffffff")
        case .crimson: return Color(hex: "#ffd54f")
        case .forest: return Color(hex: "#ffd54f")
        case .midnight: return Color(hex: "#ffb300")
        }
    }

    /// Black-piece colour (web `pieceB`).
    var pieceB: Color {
        switch self {
        case .classic: return Color(hex: "#1a1a1a")
        case .crimson: return Color(hex: "#3e0a0a")
        case .forest: return Color(hex: "#1b5e20")
        case .midnight: return Color(hex: "#263238")
        }
    }

    /// Frame gradient stops (web `frameBg`, 135deg).
    var frameStops: [Color] {
        switch self {
        case .classic: return [Color(hex: "#8d6e63"), Color(hex: "#5d4037"), Color(hex: "#3e2723")]
        case .crimson: return [Color(hex: "#b71c1c"), Color(hex: "#7f0000"), Color(hex: "#4a0000")]
        case .forest: return [Color(hex: "#2e7d32"), Color(hex: "#1b5e20"), Color(hex: "#0d3311")]
        case .midnight: return [Color(hex: "#37474f"), Color(hex: "#1c262b"), Color(hex: "#0d1417")]
        }
    }

    /// Frame border colour (web `frameBorder`).
    var frameBorder: Color {
        switch self {
        case .classic: return Color(hex: "#d4a017")
        case .crimson: return Color(hex: "#ffd54f")
        case .forest: return Color(hex: "#a5d6a7")
        case .midnight: return Color(hex: "#ffb300")
        }
    }
}

// MARK: - Piece sets

enum ChessPieceSet: String, CaseIterable, Identifiable {
    case classic, merida, alpha, pirouetti

    var id: String { rawValue }

    var name: String {
        switch self {
        case .classic: return "Classic"
        case .merida: return "Merida"
        case .alpha: return "Alpha"
        case .pirouetti: return "Pirouetti"
        }
    }

    /// Bundle subfolder (BundleContent.sh copies the PNGs to
    /// Content/images/chess/<set>/). Classic is the top-level
    /// Cburnett set on the website; the folder is still `classic`.
    var folder: String { rawValue }
}

// MARK: - Stored choices

enum ChessThemeStore {
    static let themeKey = "ghar.chess.theme"
    static let pieceSetKey = "ghar.chess.pieceset"

    static var boardTheme: ChessBoardTheme {
        get {
            let raw = UserDefaults.standard.string(forKey: themeKey) ?? "classic"
            return ChessBoardTheme(rawValue: raw) ?? .classic
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: themeKey) }
    }

    static var pieceSet: ChessPieceSet {
        get {
            let raw = UserDefaults.standard.string(forKey: pieceSetKey) ?? "classic"
            return ChessPieceSet(rawValue: raw) ?? .classic
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: pieceSetKey) }
    }
}

// MARK: - Piece artwork

/// The bundled PNG for one piece in one set, or nil when the art
/// hasn't been bundled yet (before the chess-pieces tarball is
/// extracted + rebuilt). Callers fall back to the Unicode glyph.
/// File naming matches the website: Chess_<type><l|d>t45.png
/// (l = white, d = black; the "t" before 45 is part of the name).
func chessPieceImage(set: ChessPieceSet, kind: ChessPieceKind, color: ChessColor) -> UIImage? {
    let typeLetter: String
    switch kind {
    case .king: typeLetter = "k"
    case .queen: typeLetter = "q"
    case .rook: typeLetter = "r"
    case .bishop: typeLetter = "b"
    case .knight: typeLetter = "n"
    case .pawn: typeLetter = "p"
    }
    let name = "Chess_\(typeLetter)\(color == .white ? "l" : "d")t45"
    guard let url = Bundle.main.url(forResource: name, withExtension: "png",
                                    subdirectory: "Content/images/chess/\(set.folder)"),
          let img = UIImage(contentsOfFile: url.path) else { return nil }
    return img
}

/// A chess piece rendered with the selected set's artwork when it
/// is bundled, otherwise the Unicode glyph (the old rendering).
/// The artwork is a black-and-white PNG; the board theme's piece
/// colours are applied as a tint only when the set is the classic
/// glyph fallback — the PNGs carry their own colours.
struct ChessPieceArt: View {
    let piece: ChessPiece
    let set: ChessPieceSet
    let size: CGFloat

    var body: some View {
        if let img = chessPieceImage(set: set, kind: piece.kind, color: piece.color) {
            Image(uiImage: img)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            // ChessPiece.glyph — the same Unicode piece the board
            // used before the artwork was bundled.
            Text(piece.glyph)
                .font(.system(size: size * 0.85))
        }
    }
}

// MARK: - Theme pickers (shared by solo + friend chess)

/// Board-theme picker: a pill per theme with two dots (the theme's
/// piece colours) + the name — the website's `.chess-theme` button.
struct ChessBoardThemePicker: View {
    @Binding var theme: ChessBoardTheme
    private let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("🎨 Board theme")
                .font(.subheadline).bold()
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(ChessBoardTheme.allCases) { t in
                    Button {
                        theme = t
                        ChessThemeStore.boardTheme = t
                    } label: {
                        HStack(spacing: 6) {
                            ZStack {
                                Circle().fill(t.pieceB).frame(width: 20, height: 20)
                                Text("♞").font(.system(size: 11)).foregroundStyle(t.pieceW)
                            }
                            ZStack {
                                Circle().fill(t.pieceW).frame(width: 20, height: 20)
                                Text("♟").font(.system(size: 11)).foregroundStyle(t.pieceB)
                            }
                            Text(t.name)
                                .font(.caption).bold()
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color(.systemBackground))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(theme == t ? Color.orange : Color.gray.opacity(0.2), lineWidth: theme == t ? 2 : 1))
                        .shadow(color: .black.opacity(0.06), radius: 2, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

/// Piece-set picker: a 2×2 grid of pills with each set's knight art + name.
struct ChessPieceSetPicker: View {
    @Binding var pieceSet: ChessPieceSet
    private let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("♞ Piece set")
                .font(.subheadline).bold()
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(ChessPieceSet.allCases) { s in
                    Button {
                        pieceSet = s
                        ChessThemeStore.pieceSet = s
                    } label: {
                        HStack(spacing: 6) {
                            if let img = chessPieceImage(set: s, kind: .knight, color: .white) {
                                Image(uiImage: img)
                                    .resizable().scaledToFit()
                                    .frame(width: 26, height: 26)
                            } else {
                                Text("♞").font(.system(size: 22))
                            }
                            Text(s.name)
                                .font(.caption).bold()
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color(.systemBackground))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(pieceSet == s ? Color.orange : Color.gray.opacity(0.2), lineWidth: pieceSet == s ? 2 : 1))
                        .shadow(color: .black.opacity(0.06), radius: 2, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
