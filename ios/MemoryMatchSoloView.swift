import SwiftUI

/// Memory Match, solo — the same 4-column board as the friend duel,
/// played alone: match all the pairs, fewer moves and faster is
/// better. No server, no opponent, no waiting.
///
/// Difficulties are the website's (2026-12-03): Easy 6 pairs, Medium
/// 8 pairs, Hard 12 pairs — picked on the mode screen before the game
/// starts, changeable between games. Best = fewest moves, kept locally
/// PER difficulty (ghar.memory.best.easy / .med / .hard) and shown on
/// the results screen. The old single best (ghar.memory.best.moves)
/// was the Medium (8-pair) best — it seeds the Medium best once.
///
/// Rates are the website's (Phase 1 economy, approved 2026-12-02):
/// +15 XP for a sharp finish (pairs+3 moves or fewer) else +10 XP,
/// max 3 paid games/day.
///
/// The board is dealt from the pack: words that have a picture AND a
/// recording, shuffled into pairs of cards. First occurrence of a word
/// is the picture card, second is the word card — the same deal as the
/// duel, so a kid who practises solo is practising the exact game
/// they'll play with a friend.
struct MemoryMatchSoloView: View {
    let pack: ContentPack

    /// Difficulty, exactly the website's (memory-match.html DIFFS).
    enum Difficulty: String, CaseIterable {
        case easy, med, hard
        var pairs: Int {
            switch self {
            case .easy: return 6
            case .med: return 8
            case .hard: return 12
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
            case .easy: return "A gentle warm-up"
            case .med: return "A good challenge"
            case .hard: return "For memory masters"
            }
        }
        var bestKey: String { "ghar.memory.best.\(rawValue)" }
    }

    @AppStorage("ghar.xp.total") private var totalXP = 0
    @AppStorage("ghar.memory.best.easy") private var bestEasy = 0
    @AppStorage("ghar.memory.best.med") private var bestMed = 0
    @AppStorage("ghar.memory.best.hard") private var bestHard = 0
    /// The old single best (always 8 pairs = Medium). Seeds the Medium
    /// best once on first deal, then never read again.
    @AppStorage("ghar.memory.best.moves") private var legacyBestMoves = 0
    @Environment(\.dismiss) private var dismiss

    @State private var difficulty: Difficulty = .med
    @State private var cards: [SoloMemoryCard] = []
    @State private var flipped: [Int] = []
    @State private var lock = false
    @State private var moves = 0
    @State private var pairs = 0
    @State private var startedAt: Date?
    @State private var finished = false
    @State private var xpPaid = 0
    @State private var isNewBest = false
    @State private var dealGen = 0
    @State private var finishedAt: Date?
    // SharePlay: host deals and goes first; turns alternate, a match
    // keeps your turn and scores the pair. Solo play is untouched
    // when not connected.
    @ObservedObject private var sharePlay = MemorySharePlayManager.shared
    @State private var hostTurn = true
    @State private var hostPairs = 0
    @State private var guestPairs = 0

    private var myTurn: Bool {
        !sharePlay.isConnected || hostTurn == sharePlay.isInitiator
    }
    private var myPairs: Int { sharePlay.isInitiator ? hostPairs : guestPairs }
    private var theirPairs: Int { sharePlay.isInitiator ? guestPairs : hostPairs }

    private var elapsed: TimeInterval {
        guard let startedAt else { return 0 }
        return (finishedAt ?? Date()).timeIntervalSince(startedAt)
    }

    /// The website's duel score, kept for the results screen so a
    /// solo score reads the same as a duel score:
    /// max(0, 800 - 20*moves - seconds).
    private var score: Int {
        max(0, 800 - 20 * moves - Int(elapsed))
    }

    /// Best (fewest moves) for the current difficulty. Reads the
    /// per-difficulty store; Medium falls back to the legacy single
    /// best once, so an existing 8-pair best is never lost.
    private var bestMoves: Int {
        switch difficulty {
        case .easy: return bestEasy
        case .med: return bestMed == 0 ? legacyBestMoves : bestMed
        case .hard: return bestHard
        }
    }

    private func setBest(_ moves: Int) {
        switch difficulty {
        case .easy: bestEasy = moves
        case .med:
            bestMed = moves
            legacyBestMoves = moves
        case .hard: bestHard = moves
        }
    }

    /// One-line summary of the per-difficulty bests for the picker
    /// screen ("Best — Easy: 8 · Medium: 11 · Hard: 19"), skipping
    /// difficulties with no best yet.
    private var bestLine: String {
        let parts: [(String, Int)] = [
            ("Easy", bestEasy),
            ("Medium", bestMed == 0 ? legacyBestMoves : bestMed),
            ("Hard", bestHard),
        ]
        let shown = parts.filter { $0.1 > 0 }.map { "\($0.0): \($0.1)" }
        return shown.isEmpty ? "" : "Best — " + shown.joined(separator: " · ")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack {
                    Text("🧠 Memory Match")
                        .font(.title2).bold()
                    Spacer()
                    Text("Moves: \(moves)")
                        .font(.subheadline).bold()
                    Text("Pairs: \(pairs)/\(difficulty.pairs)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if bestMoves > 0 {
                        Text("Best: \(bestMoves)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal)

                HStack(spacing: 8) {
                    Button {
                        if sharePlay.isConnected {
                            sharePlay.leave()
                        } else {
                            sharePlay.startSharePlay()
                        }
                    } label: {
                        Label(sharePlay.isConnected ? "Live" : "FaceTime",
                              systemImage: sharePlay.isConnected ? "video.fill" : "shareplay")
                    }
                    .buttonStyle(.bordered)
                    .tint(sharePlay.isConnected ? .green : .blue)
                    .font(.caption)
                    if sharePlay.isConnected {
                        Text(myTurn ? "⭐ Your turn" : "⏳ Their turn")
                            .font(.caption.bold())
                        Text("You \(myPairs) · Them \(theirPairs)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal)
                if let spMsg = sharePlay.infoMessage {
                    Text(spMsg)
                        .font(.caption2)
                        .foregroundStyle(sharePlay.isConnected ? .green : .secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }

                if cards.isEmpty {
                    // Difficulty picker (website mode screen): three
                    // big buttons, Medium pre-selected as the default.
                    VStack(spacing: 12) {
                        Text("🧠").font(.system(size: 56))
                        Text("Match the picture to its word!")
                            .font(.headline)
                        Text("Tap two cards. A match needs the picture card and the word card of the same word.")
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
                                    Text("\(diff.emoji) \(diff.label) · \(diff.pairs) pairs")
                                        .font(.headline)
                                    Text(diff.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(diff == .easy ? .green : diff == .med ? .orange : .red)
                        }
                        if bestMed > 0 || bestEasy > 0 || bestHard > 0 || legacyBestMoves > 0 {
                            Text(bestLine)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding()
                } else if finished {
                    VStack(spacing: 12) {
                        Text(sharePlay.isConnected
                             ? (myPairs > theirPairs ? "🏆 You win \(myPairs)–\(theirPairs)!"
                                : myPairs < theirPairs ? "🎉 They win \(theirPairs)–\(myPairs)!"
                                : "🤝 It's a tie \(myPairs)–\(theirPairs)!")
                             : "🎉 All matched!").font(.title2).bold()
                        Text("\(difficulty.label) · Score: \(score)")
                            .font(.headline)
                        Text("\(moves) moves · \(String(format: "%.1f", elapsed))s")
                            .foregroundStyle(.secondary)
                        if isNewBest {
                            Text("🏆 New best for \(difficulty.label) — fewest moves yet!")
                                .font(.headline)
                                .foregroundStyle(.orange)
                        } else if bestMoves > 0 {
                            Text("Best for \(difficulty.label): \(bestMoves) moves")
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
                            Button("Change difficulty") { cards = []; moves = 0; pairs = 0; finished = false }
                                .buttonStyle(.bordered)
                            Button("Done") { dismiss() }
                                .buttonStyle(.bordered)
                        }
                    }
                    .padding()
                } else {
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                            ForEach(cards) { card in
                                SoloMemoryCardView(card: card) { flip(card) }
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            }
            .navigationTitle("Memory Match")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if !cards.isEmpty && !finished {
                    ToolbarItem(placement: .primaryAction) {
                        Button("New game") { deal() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Change difficulty") {
                            dealGen += 1
                            cards = []
                            flipped = []
                            lock = false
                        }
                    }
                }
            }
        }
        .onAppear { wireSharePlay() }
        .onDisappear { sharePlay.teardown() }
        .onChange(of: sharePlay.isConnected) { _, connected in
            // Host connecting mid-game deals a fresh shared board so
            // the guest is never stranded on the difficulty picker.
            if connected && sharePlay.isInitiator && !cards.isEmpty && !finished {
                deal()
            }
        }
    }

    private func wireSharePlay() {
        sharePlay.isGameVisible = true
        sharePlay.onRemoteMessage = { msg in
            switch msg.kind {
            case "deal":
                guard let ids = msg.wordIds, let kinds = msg.kinds,
                      ids.count == kinds.count else { return }
                if let d = msg.difficulty, let diff = Difficulty(rawValue: d) {
                    difficulty = diff
                }
                let byId = Dictionary(pack.decks.flatMap { $0.words }.map { ($0.id, $0) },
                                      uniquingKeysWith: { first, _ in first })
                var laid: [SoloMemoryCard] = []
                for (id, kind) in zip(ids, kinds) {
                    guard let word = byId[id] else { return }
                    laid.append(SoloMemoryCard(word: word,
                                               kind: kind == "picture" ? .picture : .word))
                }
                dealGen += 1
                cards = laid
                flipped = []
                lock = false
                moves = 0
                pairs = 0
                hostPairs = 0
                guestPairs = 0
                hostTurn = true
                startedAt = Date()
                finishedAt = nil
                finished = false
                xpPaid = 0
                isNewBest = false
            case "flip":
                guard let index = msg.index, cards.indices.contains(index),
                      !myTurn else { return }
                applyFlip(index: index)
            case "redeal":
                // Guest asked for a new game; host deals it.
                guard sharePlay.isInitiator else { return }
                if let d = msg.difficulty, let diff = Difficulty(rawValue: d) {
                    difficulty = diff
                }
                deal()
            default:
                break
            }
        }
        sharePlay.listen()
    }

    private func deal() {
        // SharePlay guest never deals locally — ask the host, whose
        // deck both phones then share card for card.
        if sharePlay.isConnected && !sharePlay.isInitiator {
            sharePlay.send(MemorySharePlayMessage(kind: "redeal", sender: "guest",
                                                  difficulty: difficulty.rawValue))
            return
        }
        dealGen += 1
        // One-time migration: the old single best was always the
        // 8-pair (Medium) best — carry it into the Medium store so
        // the kid's record is never lost.
        if bestMed == 0 && legacyBestMoves > 0 {
            bestMed = legacyBestMoves
        }
        let candidates = pack.decks.flatMap { $0.words }
            .filter { $0.image != nil && ($0.hasAudio ?? false) }
        let picked = Array(candidates.shuffled().prefix(difficulty.pairs))
        guard picked.count == difficulty.pairs else {
            cards = []
            return
        }
        // Same deal as the duel: first occurrence = picture, second
        // = word. Two copies of each word, shuffled into 2*pairs slots.
        var laid: [SoloMemoryCard] = []
        for word in picked {
            laid.append(SoloMemoryCard(word: word, kind: .picture))
            laid.append(SoloMemoryCard(word: word, kind: .word))
        }
        cards = laid.shuffled()
        flipped = []
        lock = false
        moves = 0
        pairs = 0
        hostPairs = 0
        guestPairs = 0
        hostTurn = true
        startedAt = Date()
        finishedAt = nil
        finished = false
        xpPaid = 0
        isNewBest = false
        if sharePlay.isConnected {
            sharePlay.send(MemorySharePlayMessage(
                kind: "deal", sender: "host", difficulty: difficulty.rawValue,
                wordIds: cards.map { $0.word.id },
                kinds: cards.map { $0.kind == .picture ? "picture" : "word" }))
        }
    }

    private func flip(_ card: SoloMemoryCard) {
        guard myTurn, !lock, !card.matched, !card.flipped, !finished else { return }
        guard let index = cards.firstIndex(where: { $0.id == card.id }) else { return }
        if sharePlay.isConnected {
            sharePlay.send(MemorySharePlayMessage(
                kind: "flip", sender: sharePlay.isInitiator ? "host" : "guest",
                index: index))
        }
        applyFlip(index: index)
    }

    private func applyFlip(index: Int) {
        guard cards.indices.contains(index) else { return }
        let card = cards[index]
        guard !lock, !card.matched, !card.flipped, !finished else { return }
        DuelAudio.play(audioUrl: card.word.audioUrl)
        cards[index].flipped = true
        flipped.append(index)
        guard flipped.count == 2 else { return }
        moves += 1
        let a = cards[flipped[0]], b = cards[flipped[1]]
        if a.word.id == b.word.id && a.kind != b.kind {
            // A match: same word, different kinds.
            cards[flipped[0]].matched = true
            cards[flipped[1]].matched = true
            pairs += 1
            if sharePlay.isConnected {
                if hostTurn { hostPairs += 1 } else { guestPairs += 1 }
            }
            flipped = []
            // Ding on a match (2026-12-03, Som) — the same QuizDing
            // the main quizzes and the Places Quiz play.
            QuizDing.play()
            if pairs == difficulty.pairs { finish() }
        } else {
            // A miss: the Map Quiz buzz + error vibration (2026-12-03,
            // Som) — a wrong pair is felt as well as seen.
            QuizBuzz.play()
            lock = true
            let pair = flipped
            let gen = dealGen
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                guard gen == dealGen,
                      pair.count == 2,
                      cards.indices.contains(pair[0]),
                      cards.indices.contains(pair[1]) else { return }
                cards[pair[0]].flipped = false
                cards[pair[1]].flipped = false
                flipped = []
                lock = false
                if sharePlay.isConnected { hostTurn.toggle() }
            }
        }
    }

    private func finish() {
        finishedAt = Date()
        finished = true
        // SharePlay is just for fun with family: no XP, no best —
        // nobody farms the board with a grandparent as opponent.
        guard !sharePlay.isConnected else { xpPaid = 0; return }
        // Sharp = pairs + 3 moves or fewer (website rule). Best =
        // fewest moves, kept PER difficulty.
        let sharp = moves <= difficulty.pairs + 3
        xpPaid = SoloGameRewards.award(game: "memory", xp: sharp ? 15 : 10, maxPaidGames: 3)
        totalXP = UserDefaults.standard.integer(forKey: "ghar.xp.total")
        if bestMoves == 0 || moves < bestMoves {
            setBest(moves)
            isNewBest = true
        }
    }
}

/// A solo memory card. `fileprivate` so the card view at file scope
/// can use it; the duel view has its own identical type.
fileprivate struct SoloMemoryCard: Identifiable {
    enum Kind { case picture, word }
    let id = UUID()
    let word: Word
    let kind: Kind
    var flipped = false
    var matched = false
}

fileprivate struct SoloMemoryCardView: View {
    let card: SoloMemoryCard
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(card.matched ? Color.green.opacity(0.25)
                          : card.flipped ? Color(.systemBackground)
                          : Color.orange.opacity(0.85))
                    .overlay(RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1))
                if card.flipped || card.matched {
                    switch card.kind {
                    case .picture:
                        if let imagePath = card.word.image {
                            AsyncImage(url: URL(string: GharAPI.baseURLString + imagePath)) { phase in
                                switch phase {
                                case .success(let image):
                                    image.resizable().scaledToFit().padding(4)
                                case .failure, .empty:
                                    Text(card.word.devanagari).font(.title3)
                                @unknown default:
                                    ProgressView()
                                }
                            }
                        } else {
                            Text(card.word.devanagari).font(.title3)
                        }
                    case .word:
                        VStack(spacing: 1) {
                            Text(card.word.devanagari)
                                .font(.headline)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                            Text(card.word.romanized)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                        }
                        .padding(2)
                    }
                } else {
                    Text("🧠").font(.title2)
                }
            }
            .aspectRatio(0.85, contentMode: .fit)
        }
        .buttonStyle(.plain)
        .opacity(card.matched ? 0.55 : 1)
    }
}
