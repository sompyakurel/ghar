import SwiftUI

/// Word Scramble, solo — the same game as the friend duel, played
/// alone: unscramble six words, tap the letter tiles to build the
/// answer, hear the word whenever you like.
///
/// Difficulties are the website's (2026-12-03, word-scramble.html):
/// Easy = short words, Medium = longer words, Hard = the longest
/// words — picked on the mode screen before the game starts,
/// changeable between games. Best = most words solved correctly,
/// kept locally PER difficulty (ghar.scramble.best.easy / .med /
/// .hard, the website's keys) and shown on the results screen.
///
/// The website bands by DEVANAGARI grapheme count (2–3 / 4–5 / 6+)
/// because its tiles ARE Devanagari letters. The app's tiles are the
/// ROMANIZED letters — the word the kid actually unscrambles — so
/// the app bands by romanized length with the same numbers (2–3 /
/// 4–5 / 6+). The alphabet deck is excluded on both sides (single
/// letters can't scramble), and the app requires romanized >= 2 so a
/// 1-letter puzzle never appears. Verified 2026-12-03 against the
/// live pack (351 words): Easy 12, Medium 80, Hard 210 — every band
/// deals a full 6 words.
///
/// Rates are the website's (Phase 1 economy, approved 2026-12-02):
/// +5 XP for a clean solve, +2 XP after a miss, per word, with a
/// 30 XP/day cap for the game. A wrong check costs 5 seconds on
/// the timer, like the duel — so mashing "Check" is slower than
/// thinking.
///
/// The words are dealt from the pack: six words in the chosen
/// length band, shuffled. The letters shown are the word's own
/// letters, shuffled — same deal as the duel.
struct WordScrambleSoloView: View {
    let pack: ContentPack

    /// Difficulty, the website's bands (word-scramble.html) adapted
    /// to the app's romanized tiles — see the header doc.
    enum Difficulty: String, CaseIterable {
        case easy, med, hard
        /// Romanized-length band (inclusive).
        var range: ClosedRange<Int> {
            switch self {
            case .easy: return 2...3
            case .med: return 4...5
            case .hard: return 6...99
            }
        }
        var label: String {
            switch self {
            case .easy: return "Easy"
            case .med: return "Medium"
            case .hard: return "Hard"
            }
        }
        var emoji: String {
            switch self {
            case .easy: return "🌱"
            case .med: return "🌿"
            case .hard: return "🌳"
            }
        }
        var subtitle: String {
            switch self {
            case .easy: return "short words — a gentle start"
            case .med: return "longer words — a real challenge"
            case .hard: return "the longest words — for word masters"
            }
        }
    }

    @AppStorage("ghar.xp.total") private var totalXP = 0
    /// Best = most words solved correctly, per difficulty (the
    /// website's keys, ghar.scramble.best.<diff>).
    @AppStorage("ghar.scramble.best.easy") private var bestEasy = 0
    @AppStorage("ghar.scramble.best.med") private var bestMed = 0
    @AppStorage("ghar.scramble.best.hard") private var bestHard = 0
    @Environment(\.dismiss) private var dismiss

    @State private var difficulty: Difficulty = .med
    @State private var words: [SoloScrambleWord] = []
    @State private var index = 0
    @State private var built: [Int] = []
    @State private var feedback: String?
    @State private var feedbackGood = false
    @State private var missedCurrent = false
    @State private var solvedCurrent = false
    @State private var solvedCount = 0
    @State private var startedAt: Date?
    @State private var penaltyMs = 0
    @State private var finished = false
    @State private var xpPaid = 0
    @State private var isNewBest = false

    private var current: SoloScrambleWord? {
        guard index < words.count else { return nil }
        return words[index]
    }

    private var currentAnswer: String {
        current?.word.romanized.lowercased() ?? ""
    }

    private var builtText: String {
        guard let current else { return "" }
        return built.map { String(current.scrambled[current.scrambled.index(current.scrambled.startIndex, offsetBy: $0)]) }.joined()
    }

    private var elapsedMs: Int {
        guard let startedAt else { return 0 }
        return Int(Date().timeIntervalSince(startedAt) * 1000) + penaltyMs
    }

    /// Best (most words solved correctly) for the current difficulty.
    /// The website's rule: most correct wins, per difficulty.
    private var bestSolved: Int {
        switch difficulty {
        case .easy: return bestEasy
        case .med: return bestMed
        case .hard: return bestHard
        }
    }

    private func setBest(_ solved: Int) {
        switch difficulty {
        case .easy: bestEasy = solved
        case .med: bestMed = solved
        case .hard: bestHard = solved
        }
    }

    /// One-line summary of the per-difficulty bests for the picker
    /// screen ("Best — Easy: 5 · Medium: 6 · Hard: 4"), skipping
    /// difficulties with no best yet.
    private var bestLine: String {
        let parts: [(String, Int)] = [
            ("Easy", bestEasy),
            ("Medium", bestMed),
            ("Hard", bestHard),
        ]
        let shown = parts.filter { $0.1 > 0 }.map { "\($0.0): \($0.1)" }
        return shown.isEmpty ? "" : "Best — " + shown.joined(separator: " · ")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                HStack {
                    Text("🔤 Word Scramble")
                        .font(.title2).bold()
                    Spacer()
                    Text("Word \(min(index + 1, max(words.count, 1)))/\(words.count)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Solved: \(solvedCount)")
                        .font(.subheadline).bold()
                    Text(difficulty.label)
                        .font(.caption).bold()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.18))
                        .foregroundStyle(.orange)
                        .clipShape(Capsule())
                    if bestSolved > 0 {
                        Text("Best: \(bestSolved)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal)

                if words.isEmpty {
                    // Difficulty picker (website mode screen): three
                    // big buttons, Medium pre-selected as the default.
                    VStack(spacing: 12) {
                        Text("🔤").font(.system(size: 56))
                        Text("Unscramble the word!")
                            .font(.headline)
                        Text("Tap the letters to build the Nepali word. Hear it first if you like — and a wrong guess costs 5 seconds.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                        ForEach(Difficulty.allCases, id: \.self) { diff in
                            Button {
                                difficulty = diff
                                deal()
                            } label: {
                                VStack(spacing: 2) {
                                    Text("\(diff.emoji) \(diff.label) · \(diff.subtitle)")
                                        .font(.headline)
                                    Text("\(diff.range.lowerBound)–\(diff.range.upperBound == 99 ? "6+" : String(diff.range.upperBound)) letters")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(diff == .easy ? .green : diff == .med ? .orange : .red)
                        }
                        if bestEasy > 0 || bestMed > 0 || bestHard > 0 {
                            Text(bestLine)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding()
                } else if finished {
                    VStack(spacing: 12) {
                        Text("🎉 Done!").font(.title2).bold()
                        Text("\(difficulty.label) · You solved \(solvedCount) of \(words.count) words")
                            .font(.headline)
                        Text("Time: \(FriendGamesAPI.formatTime(elapsedMs)) (includes \(penaltyMs / 1000)s of penalties)")
                            .foregroundStyle(.secondary)
                        if isNewBest {
                            Text("🏆 New best for \(difficulty.label) — most words solved yet!")
                                .font(.headline)
                                .foregroundStyle(.orange)
                        } else if bestSolved > 0 {
                            Text("Best for \(difficulty.label): \(bestSolved) words")
                                .foregroundStyle(.secondary)
                        }
                        if xpPaid > 0 {
                            Text("⭐ +\(xpPaid) XP")
                                .font(.headline)
                                .foregroundStyle(.orange)
                        } else {
                            Text("Daily limit reached — more XP tomorrow!")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 12) {
                            Button("🔄 Play again") { deal() }
                                .buttonStyle(.borderedProminent)
                            Button("Change difficulty") { words = [] }
                                .buttonStyle(.bordered)
                            Button("Done") { dismiss() }
                                .buttonStyle(.bordered)
                        }
                    }
                    .padding()
                } else if let current {
                    VStack(spacing: 14) {
                        Text(current.word.devanagari)
                            .font(.system(size: 44)).bold()
                        Text("Hint: \(current.word.english)")
                            .foregroundStyle(.secondary)
                        Button("🔊 Hear it") { DuelAudio.play(audioUrl: current.word.audioUrl) }
                            .buttonStyle(.bordered)
                        // The word being built, as tiles.
                        HStack(spacing: 4) {
                            ForEach(0..<currentAnswer.count, id: \.self) { i in
                                Text(i < builtText.count
                                     ? String(builtText[builtText.index(builtText.startIndex, offsetBy: i)])
                                     : "＿")
                                    .font(.title2).bold()
                                    .frame(width: 30, height: 40)
                                    .background(Color(.secondarySystemBackground))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }
                        // The scrambled letters, as tappable tiles.
                        // (FlowLayout is shared with the parent
                        // dashboard — the flow wraps long words.)
                        FlowLayout(spacing: 8) {
                            ForEach(Array(current.scrambled.enumerated()), id: \.offset) { offset, ch in
                                Button(String(ch)) {
                                    guard !built.contains(offset), built.count < currentAnswer.count else { return }
                                    built.append(offset)
                                }
                                .font(.title2).bold()
                                .frame(width: 44, height: 48)
                                .background(built.contains(offset) ? Color.gray.opacity(0.3) : Color.orange.opacity(0.25))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .disabled(built.contains(offset))
                            }
                        }
                        .padding(.horizontal)
                        HStack(spacing: 12) {
                            Button("Check") { check() }
                                .buttonStyle(.borderedProminent)
                                .disabled(built.count != currentAnswer.count || solvedCurrent)
                            Button("Clear") { built = [] }
                                .buttonStyle(.bordered)
                            Button("Skip") { next(missed: true) }
                                .buttonStyle(.bordered)
                                .disabled(solvedCurrent)
                        }
                        if let feedback {
                            Text(feedback)
                                .font(.headline)
                                .foregroundStyle(feedbackGood ? .green : .red)
                        }
                    }
                    .padding(.horizontal)
                    Spacer()
                }
            }
            .navigationTitle("Word Scramble")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if !words.isEmpty && !finished {
                    ToolbarItem(placement: .primaryAction) {
                        Button("New game") { deal() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Change difficulty") { words = [] }
                    }
                }
            }
        }
    }

    private func deal() {
        // The website's bands, adapted to the app's romanized tiles:
        // Easy 2–3 letters, Medium 4–5, Hard 6+. The alphabet deck
        // is excluded (single letters can't scramble) and romanized
        // must be >= 2 so a 1-letter puzzle never appears. Deduped by
        // romanized answer — two words can share a spelling (e.g. 'ma'
        // twice in daily-conversations), and the same answer twice in
        // one game would be a broken puzzle.
        let band = difficulty.range
        var seen = Set<String>()
        let candidates = pack.decks
            .filter { $0.id != "alphabet" }
            .flatMap { $0.words }
            .filter { word in
                let n = word.romanized.count
                guard band.contains(n) else { return false }
                let key = word.romanized.lowercased()
                guard !seen.contains(key) else { return false }
                seen.insert(key)
                return true
            }
        let picked = Array(candidates.shuffled().prefix(6))
        words = picked.map { SoloScrambleWord(word: $0) }
        index = 0
        built = []
        feedback = nil
        missedCurrent = false
        solvedCount = 0
        startedAt = Date()
        penaltyMs = 0
        finished = false
        xpPaid = 0
        isNewBest = false
    }

    private func check() {
        guard current != nil else { return }
        // Solved-state guard: a double-tap on Check inside the 0.9s
        // window used to count the same word twice, pay +5 twice,
        // and skip a word. A Check-then-Skip did the same.
        guard !solvedCurrent else { return }
        if builtText.lowercased() == currentAnswer {
            solvedCount += 1
            // Ding on a right answer (2026-12-03, Som) — the same
            // QuizDing the main quizzes and the Places Quiz play.
            QuizDing.play()
            feedback = "✅ Solved!"
            feedbackGood = true
            solvedCurrent = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                // Only advance if we're still on this word — a Skip
                // in the window already moved on (and reset the flag).
                if solvedCurrent { next(missed: false) }
            }
        } else {
            missedCurrent = true
            penaltyMs += 5000
            // The Map Quiz buzz + error vibration on a wrong check
            // (2026-12-03, Som) — a wrong guess is felt as well as seen.
            QuizBuzz.play()
            feedback = "❌ Not quite — try again! (+5s)"
            feedbackGood = false
            built = []
        }
    }

    private func next(missed: Bool) {
        // XP per word, paid at the end: +5 clean, +2 after a miss.
        // We pay it as we go so a quit mid-game still keeps what
        // was earned; the 30/day cap is enforced by the helper.
        solvedCurrent = false
        if !missed && current != nil {
            let pay = missedCurrent ? 2 : 5
            let got = SoloGameRewards.award(game: "scramble", xp: pay, maxPaidGames: 0, maxXP: 30)
            xpPaid += got
            totalXP = UserDefaults.standard.integer(forKey: "ghar.xp.total")
        }
        built = []
        feedback = nil
        missedCurrent = false
        if index + 1 < words.count {
            index += 1
        } else {
            finished = true
            // Best = most words solved correctly, per difficulty
            // (the website's rule). A tie is not a new best.
            if solvedCount > bestSolved {
                setBest(solvedCount)
                isNewBest = true
            }
        }
    }
}

/// A solo scramble word: the word, and its letters shuffled.
/// The shuffle is the word's own letters, so the answer is always
/// buildable — the same deal as the duel.
fileprivate struct SoloScrambleWord {
    let word: Word
    let scrambled: String

    init(word: Word) {
        self.word = word
        var letters = Array(word.romanized.lowercased())
        // Don't hand them the answer: reshuffle until it differs.
        var shuffled = letters.shuffled()
        var guardCount = 0
        while String(shuffled) == word.romanized.lowercased() && guardCount < 10 {
            shuffled = letters.shuffled()
            guardCount += 1
        }
        letters = shuffled
        self.scrambled = String(letters)
    }
}
