import SwiftUI

/// Word Scramble duel — both players unscramble the SAME six words
/// (the same scrambled letters, issued by the server). The server
/// compares words solved, then total time.
///
/// - Each word shows its Devanagari, an English hint, and a "Hear
///   it" button (the recorded clip). Tap letter tiles to build the
///   word, then Check. A wrong check adds a 5-second penalty.
/// - Score = words solved (0–6). Time = the run's elapsed time plus
///   the penalties. Skipping a word counts it unsolved.
/// - Premium at BOTH doors (Som's final rule, 2026-11-13): a free
///   account can neither start one nor play one it was invited to.
///   The hub enforces that before this view ever opens.
struct WordScrambleDuelView: View {
    let game: FriendGame
    let pack: ContentPack?
    let onDone: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var words: [FriendGameScrambleWord] = []
    @State private var index = 0
    @State private var built: [Int] = []
    @State private var used: Set<Int> = []
    @State private var solvedCount = 0
    @State private var penaltyMs = 0
    @State private var startTime: Date?
    @State private var feedback: String?
    @State private var feedbackGood = false
    @State private var solvedCurrent = false
    @State private var finished = false
    @State private var submitting = false
    @State private var submitError: String?
    @State private var resultGame: FriendGame?
    // The run's time, frozen at finish() so a retry re-sends the
    // same score + time instead of a longer one.
    @State private var finalTimeMs: Int?

    private var childId: String {
        UserDefaults.standard.string(forKey: "ghar.account.childId") ?? ""
    }

    private var opponentName: String {
        game.opponent.nickname.isEmpty ? "Friend" : game.opponent.nickname
    }

    private var currentWord: Word? {
        guard index < words.count else { return nil }
        let byId: [String: Word] = {
            guard let pack else { return [:] }
            var map: [String: Word] = [:]
            for deck in pack.decks {
                for word in deck.words { map[word.id] = word }
            }
            return map
        }()
        return byId[words[index].word]
    }

    private var currentAnswer: String {
        (currentWord?.romanized ?? "").lowercased()
    }

    private var builtText: String {
        guard index < words.count else { return "" }
        let scrambled = words[index].scrambled
        return built.map { String(scrambled[scrambled.index(scrambled.startIndex, offsetBy: $0)]) }.joined()
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                if words.isEmpty {
                    ProgressView("Loading the words…")
                        .padding()
                } else if finished {
                    Text("All done! 🎉").font(.title2).bold()
                    Text("You solved \(solvedCount)/\(words.count) words.")
                        .foregroundStyle(.secondary)
                    if submitting { ProgressView("Sending your score…") }
                } else {
                    Text("🔤 Word \(index + 1) of \(words.count) · vs \(opponentName)")
                        .font(.title3).bold()
                    Text(currentWord?.devanagari ?? "")
                        .font(.system(size: 34)).bold()
                    HStack(spacing: 8) {
                        Text("Hint: \(currentWord?.english ?? "")")
                            .foregroundStyle(.secondary)
                        Button("🔊 Hear it") {
                            playAudio()
                        }
                        .buttonStyle(.bordered)
                        .disabled(currentWord?.audioUrl == nil)
                    }
                    // The word being built.
                    Text(builtText.isEmpty ? "· · ·" : builtText)
                        .font(.system(size: 26, weight: .bold))
                        .tracking(3)
                        .frame(minHeight: 36)
                    // The scrambled letter tiles.
                    FlowLayout(spacing: 8) {
                        ForEach(Array(words[index].scrambled.enumerated()), id: \.offset) { offset, ch in
                            Button(String(ch)) {
                                guard !used.contains(offset) else { return }
                                used.insert(offset)
                                built.append(offset)
                            }
                            .buttonStyle(.bordered)
                            .font(.title2).bold()
                            .disabled(used.contains(offset))
                            .opacity(used.contains(offset) ? 0.4 : 1.0)
                        }
                    }
                    if let feedback {
                        Text(feedback)
                            .foregroundStyle(feedbackGood ? .green : .red)
                            .font(.subheadline)
                    }
                    HStack(spacing: 12) {
                        Button("Check") { check() }
                            .buttonStyle(.borderedProminent)
                            .disabled(built.isEmpty || solvedCurrent)
                        Button("Clear") {
                            built = []; used = []
                        }
                        .buttonStyle(.bordered)
                        Button("Skip word") { next() }
                            .buttonStyle(.bordered)
                            .disabled(solvedCurrent)
                    }
                    Text("✅ \(solvedCount) solved · +5s per wrong check")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let submitError {
                    Text(submitError).foregroundStyle(.red).font(.caption)
                    if finished, resultGame == nil {
                        Button("Try sending again") { submitResult() }
                            .buttonStyle(.bordered)
                            .disabled(submitting)
                    }
                }
            }
            .padding()
        }
        .task { await setup() }
        .sheet(item: $resultGame, onDismiss: { dismiss() }) { g in
            FriendGameResultView(game: g, pack: pack, onDone: onDone)
        }
    }

    private func setup() async {
        guard words.isEmpty else { return }
        // The hub list doesn't carry the game's state — the server
        // only sends `state` on the detail fetch — so the second
        // player opens with a stateless game. Fetch the detail when
        // the payload is missing; the creator's game already has
        // it, so no call there.
        var payload = game.state?.payload
        if payload?.words == nil || payload?.words?.isEmpty == true {
            if let fresh = try? await FriendGamesAPI.get(childId: childId, gameId: game.id) {
                payload = fresh.state?.payload
            }
        }
        guard let payloadWords = payload?.words, !payloadWords.isEmpty else {
            submitError = "This duel's words didn't come through. Try again from the hub."
            return
        }
        words = payloadWords
        // Guard (audit R21): every word must resolve in the local
        // pack. A missing word leaves a round with no answer to
        // build. Show the error instead of dealing a broken game.
        let packIDs: Set<String> = {
            guard let pack else { return [] }
            var ids: Set<String> = []
            for deck in pack.decks {
                for word in deck.words { ids.insert(word.id) }
            }
            return ids
        }()
        guard words.allSatisfy({ packIDs.contains($0.word) }) else {
            submitError = "This duel's words didn't come through. Try again from the hub."
            words = []
            return
        }
        startTime = Date()
    }

    private func playAudio() {
        DuelAudio.play(audioUrl: currentWord?.audioUrl)
    }

    private func check() {
        // Solved-state guard: a double-tap on Check inside the 0.9s
        // window used to count the same word twice and skip a word.
        guard !solvedCurrent else { return }
        let guess = builtText.lowercased()
        if guess == currentAnswer {
            solvedCount += 1
            feedback = "✅ Solved!"
            feedbackGood = true
            solvedCurrent = true
            // Ding on a correct check, same as solo Word Scramble.
            QuizDing.play()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                // Only advance if we're still on this word — a Skip
                // in the window already moved on (and reset the flag).
                if solvedCurrent { next() }
            }
        } else {
            penaltyMs += 5000
            feedback = "✗ Not quite — that's +5 seconds. Try again!"
            feedbackGood = false
            // Buzz on a wrong check, same as solo Word Scramble.
            QuizBuzz.play()
            // Clear the built word, like the solo — re-tapping Check
            // on the same wrong guess just racks up +5s penalties.
            built = []; used = []
        }
    }

    private func next() {
        solvedCurrent = false
        index += 1
        built = []; used = []
        feedback = nil
        if index >= words.count {
            finish()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        finalTimeMs = Int(Date().timeIntervalSince(startTime ?? Date()) * 1000) + penaltyMs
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
                    childId: childId, gameId: game.id, score: solvedCount, timeMs: finalTimeMs ?? 0)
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

// The letter tiles use the shared FlowLayout from
// ParentDashboardView.swift (same file-scope Layout, wraps like the
// website's tile row).
