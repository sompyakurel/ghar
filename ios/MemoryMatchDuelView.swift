import SwiftUI

/// Memory Match duel — both players flip the SAME server-dealt board
/// (the same 8 words, the same layout), and the server compares score,
/// then time.
///
/// - 4×4 grid, 8 pairs. The first occurrence of each word is its
///   picture card, the second its word card (Devanagari + romanized).
///   A match needs the same word AND different kinds (pic + word).
/// - Tapping a card plays the word's recorded clip.
/// - Score rewards fewer moves and faster finishing, exactly like the
///   website: score = max(0, 800 − 20 × moves − seconds).
///   (A perfect 8-move run in 30s scores 800 − 160 − 30 = 610.)
/// - Free tier: Memory Match duels are one of the three free friend
///   games, so any signed-in learner can play one.
struct MemoryMatchDuelView: View {
    let game: FriendGame
    let pack: ContentPack?
    let onDone: () -> Void

    @Environment(\.dismiss) private var dismiss

    /// fileprivate (not private): the card view below, at file scope,
    /// needs to see this type.
    fileprivate struct DuelCard: Identifiable {
        let id = UUID()
        let wordId: String
        let kind: Kind
        let word: Word
        var matched = false
        var flipped = false
        enum Kind { case pic, word }
    }

    @State private var cards: [DuelCard] = []
    @State private var firstIndex: Int?
    @State private var lock = false
    @State private var moves = 0
    @State private var pairs = 0
    @State private var startTime: Date?
    @State private var finished = false
    @State private var submitting = false
    @State private var submitError: String?
    @State private var resultGame: FriendGame?
    // The run's score + time, frozen at finish() so a retry
    // re-sends the same values instead of recomputing them.
    @State private var finalScore: Int?
    @State private var finalTimeMs: Int?

    private var childId: String {
        UserDefaults.standard.string(forKey: "ghar.account.childId") ?? ""
    }

    private var opponentName: String {
        game.opponent.nickname.isEmpty ? "Friend" : game.opponent.nickname
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("🧠 Memory duel vs \(opponentName)")
                    .font(.title2).bold()
                Text("Moves: \(moves) · Pairs: \(pairs)/8")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                if cards.isEmpty {
                    ProgressView("Dealing the board…")
                        .padding()
                } else {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                        ForEach(cards.indices, id: \.self) { i in
                            MemoryDuelCardView(card: cards[i]) {
                                tapCard(i)
                            }
                            .aspectRatio(3 / 4, contentMode: .fit)
                        }
                    }
                    .padding(.horizontal)
                    Text("Match each picture with its word. Fewer moves and faster finishing score higher.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                if let submitError {
                    Text(submitError).foregroundStyle(.red).font(.caption)
                    if finished, resultGame == nil {
                        Button("Try sending again") { submitResult() }
                            .buttonStyle(.bordered)
                            .disabled(submitting)
                    }
                }
                if submitting {
                    ProgressView("Sending your score…")
                }
            }
            .padding(.vertical)
        }
        .task { await setup() }
        .sheet(item: $resultGame, onDismiss: { dismiss() }) { g in
            FriendGameResultView(game: g, pack: pack, onDone: onDone)
        }
    }

    private func setup() async {
        guard cards.isEmpty else { return }
        // The hub list doesn't carry the game's state — the server
        // only sends `state` on the detail fetch — so the second
        // player opens with a stateless game. Fetch the detail when
        // the payload is missing; the creator's game already has
        // it, so no call there.
        var payload = game.state?.payload
        if payload?.layout == nil || payload?.layout?.count != 16 {
            if let fresh = try? await FriendGamesAPI.get(childId: childId, gameId: game.id) {
                payload = fresh.state?.payload
            }
        }
        guard let layout = payload?.layout, layout.count == 16 else {
            submitError = "This duel's board didn't come through. Try again from the hub."
            return
        }
        let byId: [String: Word] = {
            guard let pack else { return [:] }
            var map: [String: Word] = [:]
            for deck in pack.decks {
                for word in deck.words { map[word.id] = word }
            }
            return map
        }()
        var seen: Set<String> = []
        cards = layout.compactMap { wordId in
            guard let word = byId[wordId] else { return nil }
            let kind: DuelCard.Kind = seen.contains(wordId) ? .word : .pic
            seen.insert(wordId)
            return DuelCard(wordId: wordId, kind: kind, word: word)
        }
        // Guard (audit R21): a challenge word missing from the local
        // pack is dropped by the compactMap above, so fewer than 16
        // cards would be dealt and pairs == 8 could never be reached
        // — a playable but unwinnable board. Show the error instead
        // of dealing a broken game.
        guard cards.count == 16 else {
            submitError = "This duel's board didn't come through. Try again from the hub."
            cards = []
            return
        }
        startTime = Date()
    }

    private func tapCard(_ index: Int) {
        guard !lock, !cards[index].matched, !cards[index].flipped, !finished else { return }
        // Play the word's recorded clip, like the website does.
        DuelAudio.play(audioUrl: cards[index].word.audioUrl)
        cards[index].flipped = true
        guard let first = firstIndex else {
            firstIndex = index
            return
        }
        moves += 1
        let firstCard = cards[first]
        let secondCard = cards[index]
        firstIndex = nil
        if firstCard.wordId == secondCard.wordId && firstCard.kind != secondCard.kind {
            cards[first].matched = true
            cards[index].matched = true
            pairs += 1
            // Ding on a match, same as solo Memory Match.
            QuizDing.play()
            if pairs == 8 {
                finish()
            }
        } else {
            // Buzz on a mismatch, same as solo Memory Match.
            QuizBuzz.play()
            lock = true
            let a = first, b = index
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                cards[a].flipped = false
                cards[b].flipped = false
                lock = false
            }
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        let elapsed = Date().timeIntervalSince(startTime ?? Date())
        finalTimeMs = Int(elapsed * 1000)
        // The website's scoring: 800 − 20 per move − 1 per second.
        finalScore = max(0, 800 - 20 * moves - Int(elapsed))
        submitResult()
    }

    /// Sends the run's score + time. Retryable: the retry button
    /// calls this again with the same frozen values, so a failed
    /// submit no longer loses the whole run.
    private func submitResult() {
        guard !submitting else { return }
        submitting = true
        submitError = nil
        Task {
            do {
                let updated = try await FriendGamesAPI.result(
                    childId: childId, gameId: game.id, score: finalScore ?? 0, timeMs: finalTimeMs ?? 0)
                submitting = false
                _ = await FriendGamesAPI.claimRewards(childId: childId)
                resultGame = updated
                onDone()
            } catch {
                submitting = false
                submitError = (error as? AuthError)?.message ?? "Couldn't send your score. Tap below to try again."
            }
        }
    }
}

/// One card in the duel grid. Face-down it shows 🏠; face-up a
/// picture card shows the word's illustration, a word card its
/// Devanagari + romanized. Matched pairs stay face-up, dimmed.
private struct MemoryDuelCardView: View {
    let card: MemoryMatchDuelView.DuelCard
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(card.matched ? Color.green.opacity(0.25) : Color(.systemBackground))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(card.flipped || card.matched ? Color.accentColor : Color(.systemGray4), lineWidth: 2))
                if card.flipped || card.matched {
                    if card.kind == .pic {
                        if let imagePath = card.word.image, imagePath.hasPrefix("/") {
                            AsyncImage(url: URL(string: GharAPI.baseURLString + imagePath)) { phase in
                                switch phase {
                                case .success(let image):
                                    image.resizable().scaledToFill()
                                case .failure, .empty:
                                    Text("🖼️").font(.largeTitle)
                                @unknown default:
                                    Text("🖼️").font(.largeTitle)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        } else {
                            Text("🖼️").font(.largeTitle)
                        }
                    } else {
                        VStack(spacing: 2) {
                            Text(card.word.devanagari)
                                .font(.title3).bold()
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                            Text(card.word.romanized)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                        }
                        .padding(4)
                    }
                } else {
                    Text("🏠").font(.largeTitle)
                }
            }
        }
        .buttonStyle(.plain)
        .opacity(card.matched ? 0.6 : 1.0)
        .disabled(card.matched)
    }
}
