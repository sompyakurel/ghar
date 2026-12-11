import SwiftUI

/// Pedagogical Devanagari stroke-order data & animated Watch/Hint overlays.
///
/// Every stroke is a polyline of normalized points in [0...1] x [0...1] inside
/// the letter's square drawing box. Following standard Nepali handwriting
/// pedagogy, character bodies/vertical stems are drawn first and the top
/// horizontal headline (*shirorekha*, `—`) is always drawn LAST.
enum DevanagariStrokes {
    static let shirorekha: [CGPoint] = [CGPoint(x: 0.14, y: 0.24), CGPoint(x: 0.86, y: 0.24)]

    /// Returns ordered strokes for a single Devanagari letter or digit, or `nil`
    /// for multi-character words/names (which fall back to glyph outline Watch).
    static func strokes(for text: String) -> [[CGPoint]]? {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return table[key]
    }

    private static let table: [String: [[CGPoint]]] = [
        // MARK: - Vowels (स्वर)
        "अ": [
            [CGPoint(x: 0.24, y: 0.34), CGPoint(x: 0.42, y: 0.30), CGPoint(x: 0.46, y: 0.44), CGPoint(x: 0.32, y: 0.52)],
            [CGPoint(x: 0.32, y: 0.52), CGPoint(x: 0.50, y: 0.58), CGPoint(x: 0.48, y: 0.76), CGPoint(x: 0.28, y: 0.76), CGPoint(x: 0.20, y: 0.64)],
            [CGPoint(x: 0.46, y: 0.52), CGPoint(x: 0.68, y: 0.52)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "आ": [
            [CGPoint(x: 0.20, y: 0.34), CGPoint(x: 0.36, y: 0.30), CGPoint(x: 0.40, y: 0.44), CGPoint(x: 0.28, y: 0.52)],
            [CGPoint(x: 0.28, y: 0.52), CGPoint(x: 0.44, y: 0.58), CGPoint(x: 0.42, y: 0.76), CGPoint(x: 0.24, y: 0.76), CGPoint(x: 0.18, y: 0.64)],
            [CGPoint(x: 0.40, y: 0.52), CGPoint(x: 0.58, y: 0.52)],
            [CGPoint(x: 0.58, y: 0.24), CGPoint(x: 0.58, y: 0.82)],
            [CGPoint(x: 0.74, y: 0.24), CGPoint(x: 0.74, y: 0.82)],
            shirorekha,
        ],
        "इ": [
            [CGPoint(x: 0.52, y: 0.24), CGPoint(x: 0.52, y: 0.36)],
            [CGPoint(x: 0.52, y: 0.36), CGPoint(x: 0.32, y: 0.40), CGPoint(x: 0.34, y: 0.52), CGPoint(x: 0.62, y: 0.58), CGPoint(x: 0.60, y: 0.72), CGPoint(x: 0.34, y: 0.74), CGPoint(x: 0.56, y: 0.86)],
            shirorekha,
        ],
        "ई": [
            [CGPoint(x: 0.52, y: 0.24), CGPoint(x: 0.52, y: 0.36)],
            [CGPoint(x: 0.52, y: 0.36), CGPoint(x: 0.32, y: 0.40), CGPoint(x: 0.34, y: 0.52), CGPoint(x: 0.62, y: 0.58), CGPoint(x: 0.60, y: 0.72), CGPoint(x: 0.34, y: 0.74), CGPoint(x: 0.56, y: 0.86)],
            [CGPoint(x: 0.52, y: 0.24), CGPoint(x: 0.56, y: 0.10), CGPoint(x: 0.70, y: 0.12)],
            shirorekha,
        ],
        "उ": [
            [CGPoint(x: 0.30, y: 0.34), CGPoint(x: 0.56, y: 0.32), CGPoint(x: 0.58, y: 0.46), CGPoint(x: 0.42, y: 0.52)],
            [CGPoint(x: 0.42, y: 0.52), CGPoint(x: 0.64, y: 0.60), CGPoint(x: 0.60, y: 0.78), CGPoint(x: 0.36, y: 0.80), CGPoint(x: 0.24, y: 0.68)],
            shirorekha,
        ],
        "ऊ": [
            [CGPoint(x: 0.26, y: 0.34), CGPoint(x: 0.50, y: 0.32), CGPoint(x: 0.52, y: 0.46), CGPoint(x: 0.38, y: 0.52)],
            [CGPoint(x: 0.38, y: 0.52), CGPoint(x: 0.58, y: 0.60), CGPoint(x: 0.54, y: 0.78), CGPoint(x: 0.30, y: 0.80), CGPoint(x: 0.20, y: 0.68)],
            [CGPoint(x: 0.52, y: 0.52), CGPoint(x: 0.74, y: 0.50), CGPoint(x: 0.78, y: 0.68)],
            shirorekha,
        ],
        "ए": [
            [CGPoint(x: 0.34, y: 0.24), CGPoint(x: 0.34, y: 0.58), CGPoint(x: 0.52, y: 0.80)],
            [CGPoint(x: 0.64, y: 0.24), CGPoint(x: 0.64, y: 0.54), CGPoint(x: 0.46, y: 0.58)],
            shirorekha,
        ],
        "ऐ": [
            [CGPoint(x: 0.34, y: 0.24), CGPoint(x: 0.34, y: 0.58), CGPoint(x: 0.52, y: 0.80)],
            [CGPoint(x: 0.64, y: 0.24), CGPoint(x: 0.64, y: 0.54), CGPoint(x: 0.46, y: 0.58)],
            [CGPoint(x: 0.62, y: 0.24), CGPoint(x: 0.44, y: 0.08)],
            shirorekha,
        ],
        "ओ": [
            [CGPoint(x: 0.20, y: 0.34), CGPoint(x: 0.36, y: 0.30), CGPoint(x: 0.40, y: 0.44), CGPoint(x: 0.28, y: 0.52)],
            [CGPoint(x: 0.28, y: 0.52), CGPoint(x: 0.44, y: 0.58), CGPoint(x: 0.42, y: 0.76), CGPoint(x: 0.24, y: 0.76)],
            [CGPoint(x: 0.40, y: 0.52), CGPoint(x: 0.58, y: 0.52)],
            [CGPoint(x: 0.58, y: 0.24), CGPoint(x: 0.58, y: 0.82)],
            [CGPoint(x: 0.74, y: 0.24), CGPoint(x: 0.74, y: 0.82)],
            [CGPoint(x: 0.74, y: 0.24), CGPoint(x: 0.56, y: 0.08)],
            shirorekha,
        ],
        "औ": [
            [CGPoint(x: 0.20, y: 0.34), CGPoint(x: 0.36, y: 0.30), CGPoint(x: 0.40, y: 0.44), CGPoint(x: 0.28, y: 0.52)],
            [CGPoint(x: 0.28, y: 0.52), CGPoint(x: 0.44, y: 0.58), CGPoint(x: 0.42, y: 0.76), CGPoint(x: 0.24, y: 0.76)],
            [CGPoint(x: 0.40, y: 0.52), CGPoint(x: 0.58, y: 0.52)],
            [CGPoint(x: 0.58, y: 0.24), CGPoint(x: 0.58, y: 0.82)],
            [CGPoint(x: 0.74, y: 0.24), CGPoint(x: 0.74, y: 0.82)],
            [CGPoint(x: 0.74, y: 0.24), CGPoint(x: 0.54, y: 0.08)],
            [CGPoint(x: 0.74, y: 0.24), CGPoint(x: 0.66, y: 0.08)],
            shirorekha,
        ],

        // MARK: - Consonants (व्यञ्जन)
        "क": [
            [CGPoint(x: 0.52, y: 0.24), CGPoint(x: 0.52, y: 0.82)],
            [CGPoint(x: 0.52, y: 0.46), CGPoint(x: 0.34, y: 0.40), CGPoint(x: 0.24, y: 0.52), CGPoint(x: 0.34, y: 0.64), CGPoint(x: 0.52, y: 0.54), CGPoint(x: 0.70, y: 0.46), CGPoint(x: 0.78, y: 0.58), CGPoint(x: 0.68, y: 0.70)],
            shirorekha,
        ],
        "ख": [
            [CGPoint(x: 0.24, y: 0.34), CGPoint(x: 0.38, y: 0.44), CGPoint(x: 0.28, y: 0.58), CGPoint(x: 0.46, y: 0.74), CGPoint(x: 0.70, y: 0.64)],
            [CGPoint(x: 0.70, y: 0.24), CGPoint(x: 0.70, y: 0.82)],
            [CGPoint(x: 0.70, y: 0.46), CGPoint(x: 0.52, y: 0.48), CGPoint(x: 0.54, y: 0.62), CGPoint(x: 0.70, y: 0.60)],
            shirorekha,
        ],
        "ग": [
            [CGPoint(x: 0.36, y: 0.24), CGPoint(x: 0.36, y: 0.64), CGPoint(x: 0.24, y: 0.60), CGPoint(x: 0.36, y: 0.54)],
            [CGPoint(x: 0.66, y: 0.24), CGPoint(x: 0.66, y: 0.82)],
            shirorekha,
        ],
        "घ": [
            [CGPoint(x: 0.44, y: 0.32), CGPoint(x: 0.26, y: 0.42), CGPoint(x: 0.42, y: 0.54), CGPoint(x: 0.28, y: 0.66), CGPoint(x: 0.46, y: 0.72), CGPoint(x: 0.68, y: 0.60)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "ङ": [
            [CGPoint(x: 0.52, y: 0.24), CGPoint(x: 0.52, y: 0.36)],
            [CGPoint(x: 0.52, y: 0.36), CGPoint(x: 0.32, y: 0.42), CGPoint(x: 0.36, y: 0.54), CGPoint(x: 0.62, y: 0.60), CGPoint(x: 0.58, y: 0.76), CGPoint(x: 0.34, y: 0.76)],
            [CGPoint(x: 0.74, y: 0.54), CGPoint(x: 0.76, y: 0.54)],
            shirorekha,
        ],
        "च": [
            [CGPoint(x: 0.24, y: 0.46), CGPoint(x: 0.46, y: 0.46), CGPoint(x: 0.38, y: 0.62), CGPoint(x: 0.52, y: 0.70), CGPoint(x: 0.68, y: 0.58)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "छ": [
            [CGPoint(x: 0.46, y: 0.32), CGPoint(x: 0.26, y: 0.44), CGPoint(x: 0.44, y: 0.56), CGPoint(x: 0.28, y: 0.70), CGPoint(x: 0.52, y: 0.76), CGPoint(x: 0.70, y: 0.64), CGPoint(x: 0.58, y: 0.54)],
            [CGPoint(x: 0.58, y: 0.24), CGPoint(x: 0.58, y: 0.44)],
            shirorekha,
        ],
        "ज": [
            [CGPoint(x: 0.24, y: 0.50), CGPoint(x: 0.32, y: 0.68), CGPoint(x: 0.50, y: 0.68), CGPoint(x: 0.50, y: 0.48), CGPoint(x: 0.68, y: 0.48)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "झ": [
            [CGPoint(x: 0.40, y: 0.24), CGPoint(x: 0.40, y: 0.36), CGPoint(x: 0.24, y: 0.42), CGPoint(x: 0.44, y: 0.56), CGPoint(x: 0.26, y: 0.70), CGPoint(x: 0.44, y: 0.82)],
            [CGPoint(x: 0.44, y: 0.54), CGPoint(x: 0.70, y: 0.54)],
            [CGPoint(x: 0.70, y: 0.24), CGPoint(x: 0.70, y: 0.82)],
            shirorekha,
        ],
        "ट": [
            [CGPoint(x: 0.52, y: 0.24), CGPoint(x: 0.52, y: 0.40)],
            [CGPoint(x: 0.52, y: 0.40), CGPoint(x: 0.30, y: 0.52), CGPoint(x: 0.32, y: 0.72), CGPoint(x: 0.58, y: 0.78), CGPoint(x: 0.72, y: 0.72)],
            shirorekha,
        ],
        "ठ": [
            [CGPoint(x: 0.50, y: 0.24), CGPoint(x: 0.50, y: 0.40)],
            [CGPoint(x: 0.50, y: 0.40), CGPoint(x: 0.30, y: 0.54), CGPoint(x: 0.36, y: 0.74), CGPoint(x: 0.64, y: 0.74), CGPoint(x: 0.70, y: 0.54), CGPoint(x: 0.50, y: 0.40)],
            shirorekha,
        ],
        "ड": [
            [CGPoint(x: 0.54, y: 0.24), CGPoint(x: 0.54, y: 0.36)],
            [CGPoint(x: 0.54, y: 0.36), CGPoint(x: 0.32, y: 0.42), CGPoint(x: 0.36, y: 0.54), CGPoint(x: 0.66, y: 0.62), CGPoint(x: 0.60, y: 0.78), CGPoint(x: 0.32, y: 0.78)],
            shirorekha,
        ],
        "ढ": [
            [CGPoint(x: 0.52, y: 0.24), CGPoint(x: 0.52, y: 0.40)],
            [CGPoint(x: 0.52, y: 0.40), CGPoint(x: 0.30, y: 0.54), CGPoint(x: 0.34, y: 0.76), CGPoint(x: 0.64, y: 0.78), CGPoint(x: 0.68, y: 0.64), CGPoint(x: 0.54, y: 0.64)],
            shirorekha,
        ],
        "ण": [
            [CGPoint(x: 0.28, y: 0.24), CGPoint(x: 0.28, y: 0.60), CGPoint(x: 0.42, y: 0.70), CGPoint(x: 0.54, y: 0.58), CGPoint(x: 0.54, y: 0.24)],
            [CGPoint(x: 0.72, y: 0.24), CGPoint(x: 0.72, y: 0.82)],
            shirorekha,
        ],
        "त": [
            [CGPoint(x: 0.68, y: 0.48), CGPoint(x: 0.36, y: 0.48), CGPoint(x: 0.30, y: 0.62), CGPoint(x: 0.36, y: 0.78)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "थ": [
            [CGPoint(x: 0.36, y: 0.34), CGPoint(x: 0.26, y: 0.44), CGPoint(x: 0.40, y: 0.52), CGPoint(x: 0.30, y: 0.66), CGPoint(x: 0.48, y: 0.72), CGPoint(x: 0.68, y: 0.60)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "द": [
            [CGPoint(x: 0.54, y: 0.24), CGPoint(x: 0.54, y: 0.38)],
            [CGPoint(x: 0.54, y: 0.38), CGPoint(x: 0.30, y: 0.50), CGPoint(x: 0.32, y: 0.70), CGPoint(x: 0.60, y: 0.70), CGPoint(x: 0.54, y: 0.86)],
            shirorekha,
        ],
        "ध": [
            [CGPoint(x: 0.38, y: 0.34), CGPoint(x: 0.26, y: 0.44), CGPoint(x: 0.42, y: 0.54), CGPoint(x: 0.30, y: 0.68), CGPoint(x: 0.48, y: 0.72), CGPoint(x: 0.68, y: 0.60)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "न": [
            [CGPoint(x: 0.68, y: 0.48), CGPoint(x: 0.28, y: 0.48), CGPoint(x: 0.28, y: 0.62), CGPoint(x: 0.40, y: 0.58)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "प": [
            [CGPoint(x: 0.32, y: 0.24), CGPoint(x: 0.32, y: 0.56), CGPoint(x: 0.48, y: 0.62), CGPoint(x: 0.68, y: 0.56)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "फ": [
            [CGPoint(x: 0.30, y: 0.24), CGPoint(x: 0.30, y: 0.54), CGPoint(x: 0.52, y: 0.58), CGPoint(x: 0.74, y: 0.48), CGPoint(x: 0.76, y: 0.68)],
            [CGPoint(x: 0.52, y: 0.24), CGPoint(x: 0.52, y: 0.82)],
            shirorekha,
        ],
        "ब": [
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            [CGPoint(x: 0.68, y: 0.42), CGPoint(x: 0.38, y: 0.42), CGPoint(x: 0.30, y: 0.56), CGPoint(x: 0.40, y: 0.68), CGPoint(x: 0.68, y: 0.64)],
            [CGPoint(x: 0.38, y: 0.46), CGPoint(x: 0.58, y: 0.64)],
            shirorekha,
        ],
        "भ": [
            [CGPoint(x: 0.36, y: 0.32), CGPoint(x: 0.40, y: 0.64), CGPoint(x: 0.28, y: 0.60), CGPoint(x: 0.68, y: 0.56)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "म": [
            [CGPoint(x: 0.34, y: 0.24), CGPoint(x: 0.34, y: 0.66), CGPoint(x: 0.24, y: 0.60), CGPoint(x: 0.68, y: 0.58)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "य": [
            [CGPoint(x: 0.28, y: 0.32), CGPoint(x: 0.44, y: 0.44), CGPoint(x: 0.32, y: 0.62), CGPoint(x: 0.50, y: 0.70), CGPoint(x: 0.68, y: 0.60)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "र": [
            [CGPoint(x: 0.36, y: 0.24), CGPoint(x: 0.54, y: 0.40), CGPoint(x: 0.36, y: 0.58), CGPoint(x: 0.64, y: 0.82)],
            shirorekha,
        ],
        "ल": [
            [CGPoint(x: 0.68, y: 0.46), CGPoint(x: 0.52, y: 0.56), CGPoint(x: 0.38, y: 0.46), CGPoint(x: 0.26, y: 0.58), CGPoint(x: 0.36, y: 0.76)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "व": [
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            [CGPoint(x: 0.68, y: 0.42), CGPoint(x: 0.38, y: 0.42), CGPoint(x: 0.30, y: 0.56), CGPoint(x: 0.40, y: 0.68), CGPoint(x: 0.68, y: 0.64)],
            shirorekha,
        ],
        "श": [
            [CGPoint(x: 0.28, y: 0.34), CGPoint(x: 0.46, y: 0.40), CGPoint(x: 0.36, y: 0.58), CGPoint(x: 0.54, y: 0.76)],
            [CGPoint(x: 0.70, y: 0.24), CGPoint(x: 0.70, y: 0.82)],
            shirorekha,
        ],
        "ष": [
            [CGPoint(x: 0.32, y: 0.24), CGPoint(x: 0.32, y: 0.56), CGPoint(x: 0.50, y: 0.62), CGPoint(x: 0.68, y: 0.56)],
            [CGPoint(x: 0.36, y: 0.36), CGPoint(x: 0.62, y: 0.56)],
            [CGPoint(x: 0.68, y: 0.24), CGPoint(x: 0.68, y: 0.82)],
            shirorekha,
        ],
        "स": [
            [CGPoint(x: 0.28, y: 0.24), CGPoint(x: 0.44, y: 0.42), CGPoint(x: 0.28, y: 0.58), CGPoint(x: 0.46, y: 0.78)],
            [CGPoint(x: 0.42, y: 0.54), CGPoint(x: 0.70, y: 0.54)],
            [CGPoint(x: 0.70, y: 0.24), CGPoint(x: 0.70, y: 0.82)],
            shirorekha,
        ],
        "ह": [
            [CGPoint(x: 0.52, y: 0.24), CGPoint(x: 0.52, y: 0.36)],
            [CGPoint(x: 0.52, y: 0.36), CGPoint(x: 0.32, y: 0.44), CGPoint(x: 0.36, y: 0.56), CGPoint(x: 0.64, y: 0.60)],
            [CGPoint(x: 0.46, y: 0.56), CGPoint(x: 0.32, y: 0.68), CGPoint(x: 0.44, y: 0.82), CGPoint(x: 0.66, y: 0.82)],
            shirorekha,
        ],

        // MARK: - Devanagari Digits (०–९)
        "०": [[CGPoint(x: 0.50, y: 0.24), CGPoint(x: 0.30, y: 0.50), CGPoint(x: 0.50, y: 0.78), CGPoint(x: 0.70, y: 0.50), CGPoint(x: 0.50, y: 0.24)]],
        "१": [[CGPoint(x: 0.56, y: 0.36), CGPoint(x: 0.40, y: 0.34), CGPoint(x: 0.42, y: 0.48), CGPoint(x: 0.58, y: 0.48), CGPoint(x: 0.62, y: 0.78)]],
        "२": [[CGPoint(x: 0.34, y: 0.32), CGPoint(x: 0.62, y: 0.30), CGPoint(x: 0.60, y: 0.52), CGPoint(x: 0.34, y: 0.62), CGPoint(x: 0.66, y: 0.82)]],
        "३": [[CGPoint(x: 0.34, y: 0.30), CGPoint(x: 0.60, y: 0.30), CGPoint(x: 0.44, y: 0.48), CGPoint(x: 0.62, y: 0.62), CGPoint(x: 0.34, y: 0.68), CGPoint(x: 0.64, y: 0.84)]],
        "४": [[CGPoint(x: 0.36, y: 0.26), CGPoint(x: 0.64, y: 0.64), CGPoint(x: 0.36, y: 0.64), CGPoint(x: 0.64, y: 0.26)]],
        "५": [[CGPoint(x: 0.44, y: 0.26), CGPoint(x: 0.36, y: 0.46), CGPoint(x: 0.58, y: 0.46), CGPoint(x: 0.50, y: 0.66), CGPoint(x: 0.62, y: 0.82)]],
        "६": [[CGPoint(x: 0.60, y: 0.28), CGPoint(x: 0.36, y: 0.40), CGPoint(x: 0.54, y: 0.52), CGPoint(x: 0.36, y: 0.70), CGPoint(x: 0.64, y: 0.76)]],
        "७": [[CGPoint(x: 0.52, y: 0.26), CGPoint(x: 0.34, y: 0.44), CGPoint(x: 0.38, y: 0.72), CGPoint(x: 0.66, y: 0.70), CGPoint(x: 0.60, y: 0.46)]],
        "८": [[CGPoint(x: 0.60, y: 0.28), CGPoint(x: 0.38, y: 0.48), CGPoint(x: 0.38, y: 0.72), CGPoint(x: 0.64, y: 0.76)]],
        "९": [[CGPoint(x: 0.62, y: 0.36), CGPoint(x: 0.42, y: 0.30), CGPoint(x: 0.38, y: 0.48), CGPoint(x: 0.58, y: 0.52), CGPoint(x: 0.44, y: 0.82)]],
    ]
}

/// Animates real multi-stroke Devanagari writing order (body first, top bar last)
/// with numbered start badges (`1`, `2`, `3`...) and a glowing pen tip.
struct DevanagariStrokeWatchOverlay: View {
    let t: Double
    let strokes: [[CGPoint]]
    let size: CGSize

    var body: some View {
        let side = min(size.width, size.height)
        let ox = (size.width - side) / 2
        let oy = (size.height - side) / 2
        let mapPt: (CGPoint) -> CGPoint = { p in
            CGPoint(x: ox + p.x * side, y: oy + p.y * side)
        }
        let n = max(strokes.count, 1)
        let scaled = t * Double(n)
        let activeIdx = min(Int(scaled), n - 1)
        let localT = min(max(scaled - Double(activeIdx), 0), 1)

        ZStack {
            ForEach(0..<strokes.count, id: \.self) { i in
                let pts = strokes[i].map(mapPt)
                let path = smoothPath(pts)
                if i < activeIdx {
                    path.stroke(Color.blue.opacity(0.65),
                                style: StrokeStyle(lineWidth: side * 0.036, lineCap: .round, lineJoin: .round))
                } else if i == activeIdx {
                    path.trimmedPath(from: 0, to: CGFloat(localT))
                        .stroke(Color.blue,
                                style: StrokeStyle(lineWidth: side * 0.042, lineCap: .round, lineJoin: .round))
                    if let tip = pointAlong(pts, fraction: localT) {
                        Circle()
                            .fill(Color.blue)
                            .frame(width: side * 0.065, height: side * 0.065)
                            .shadow(color: .blue.opacity(0.45), radius: 5)
                            .position(tip)
                    }
                }
                if let start = pts.first {
                    Text("\(i + 1)")
                        .font(.system(size: max(10, side * 0.042), weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: max(18, side * 0.068), height: max(18, side * 0.068))
                        .background(i <= activeIdx ? Color.blue : Color.orange.opacity(0.75))
                        .clipShape(Circle())
                        .position(start)
                }
            }
        }
    }

    private func smoothPath(_ pts: [CGPoint]) -> Path {
        var p = Path()
        guard let first = pts.first else { return p }
        p.move(to: first)
        if pts.count == 2 {
            p.addLine(to: pts[1])
        } else {
            for i in 1..<pts.count {
                let prev = pts[i - 1]
                let cur = pts[i]
                let mid = CGPoint(x: (prev.x + cur.x) / 2, y: (prev.y + cur.y) / 2)
                if i == 1 {
                    p.addLine(to: mid)
                } else {
                    p.addQuadCurve(to: mid, control: prev)
                }
            }
            if let last = pts.last { p.addLine(to: last) }
        }
        return p
    }

    private func pointAlong(_ pts: [CGPoint], fraction: Double) -> CGPoint? {
        guard !pts.isEmpty else { return nil }
        if pts.count == 1 { return pts[0] }
        var segLengths: [CGFloat] = []
        var total: CGFloat = 0
        for i in 1..<pts.count {
            let d = hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
            segLengths.append(d)
            total += d
        }
        guard total > 0 else { return pts.first }
        var target = CGFloat(fraction) * total
        for i in 0..<segLengths.count {
            if target <= segLengths[i] || i == segLengths.count - 1 {
                let r = segLengths[i] > 0 ? target / segLengths[i] : 0
                return CGPoint(
                    x: pts[i].x + (pts[i + 1].x - pts[i].x) * r,
                    y: pts[i].y + (pts[i + 1].y - pts[i].y) * r
                )
            }
            target -= segLengths[i]
        }
        return pts.last
    }
}

/// Subtle numbered start-dot badges shown in Trace mode so learners always know
/// which stroke to draw first (and that the top *shirorekha* bar comes last).
struct DevanagariStrokeHintsOverlay: View {
    let strokes: [[CGPoint]]
    let size: CGSize

    var body: some View {
        let side = min(size.width, size.height)
        let ox = (size.width - side) / 2
        let oy = (size.height - side) / 2
        ZStack {
            ForEach(0..<strokes.count, id: \.self) { i in
                if let first = strokes[i].first {
                    Text("\(i + 1)")
                        .font(.system(size: max(9, side * 0.036), weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: max(16, side * 0.056), height: max(16, side * 0.056))
                        .background(Color.orange.opacity(0.85))
                        .clipShape(Circle())
                        .position(x: ox + first.x * side, y: oy + first.y * side)
                }
            }
        }
    }
}
