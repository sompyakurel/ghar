import SwiftUI
import AVFoundation

/// Quiz Blitz duel — both players answer the SAME server-issued
/// questions (the same words, the same 4 choices), and the server
/// compares clean correct answers, then time.
///
/// - Hear the target word (recorded clip, the phone's own voice
///   when a word has none), tap the matching meaning from 4
///   choices. One question at a time, in server order. A wrong tap
///   marks the question missed — the kid picks again to move on,
///   but only a clean first-try answer scores.
/// - Score = clean first-try correct (0–5 or 0–10, the duel's
///   question count). Time = elapsed ms from the first question
///   shown to the last answer.
/// - No XP per answer, no free-question cost, no Daily Quiz — the
///   only XP is the +10/+2/+5 claimed after. A miss here DOES feed
///   Shaky Words (QuizMissed), like the solo quiz — the kid didn't
///   know that word.
/// - Free tier: Quiz Blitz duels are one of the three free friend
///   games, so any signed-in learner can play one.
struct QuizBlitzDuelView: View {
    let game: FriendGame
    let pack: ContentPack?
    let onDone: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var questions: [FriendGameQuestion] = []
    @State private var index = 0
    @State private var wrongIDs: Set<String> = []
    @State private var solved = false
    @State private var cleanCorrect = 0
    @State private var startTime: Date?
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

    private var byId: [String: Word] {
        guard let pack else { return [:] }
        var map: [String: Word] = [:]
        for deck in pack.decks {
            for word in deck.words { map[word.id] = word }
        }
        return map
    }

    private var currentQuestion: FriendGameQuestion? {
        index < questions.count ? questions[index] : nil
    }

    private var targetWord: Word? {
        guard let wordId = currentQuestion?.word else { return nil }
        return byId[wordId]
    }

    private var options: [Word] {
        guard let choices = currentQuestion?.choices else { return [] }
        return choices.compactMap { byId[$0] }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                if questions.isEmpty {
                    ProgressView("Loading the questions…")
                        .padding()
                } else if finished {
                    Text("All done! 🎉").font(.title2).bold()
                    Text("You got \(cleanCorrect)/\(questions.count) clean.")
                        .foregroundStyle(.secondary)
                    if submitting { ProgressView("Sending your score…") }
                } else {
                    Text("⚡ Question \(index + 1) of \(questions.count) · vs \(opponentName)")
                        .font(.title3).bold()
                    Text("What did you hear?")
                        .font(.title2).bold()
                    Button(action: { playTarget() }) {
                        Label("Hear the word", systemImage: "speaker.wave.2.fill")
                            .font(.title2)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    // Visible stakes: a clean first try is what scores.
                    Text(wrongIDs.isEmpty ? "⭐ Clean = +1" : "😅 Missed — no point this one")
                        .font(.headline)
                        .foregroundStyle(wrongIDs.isEmpty ? .green : .orange)
                    ForEach(options) { option in
                        Button(action: { answer(option) }) {
                            VStack(spacing: 2) {
                                Text(option.english).font(.headline)
                                Text(option.romanized)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(background(for: option))
                            .foregroundStyle(.primary)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                        .disabled(solved)
                    }
                    if solved {
                        Button("Next question") { next() }
                            .buttonStyle(.borderedProminent)
                    }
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

    private func background(for option: Word) -> Color {
        if solved, option.id == targetWord?.id { return Color.green.opacity(0.2) }
        if wrongIDs.contains(option.id) { return Color.red.opacity(0.12) }
        return Color(.secondarySystemBackground)
    }

    private func setup() async {
        guard questions.isEmpty else { return }
        // The hub list doesn't carry the game's state — the server
        // only sends `state` on the detail fetch — so the second
        // player opens with a stateless game. Fetch the detail when
        // the payload is missing; the creator's game already has
        // it, so no call there.
        var payload = game.state?.payload
        if payload?.questions == nil || payload?.questions?.isEmpty == true {
            if let fresh = try? await FriendGamesAPI.get(childId: childId, gameId: game.id) {
                payload = fresh.state?.payload
            }
        }
        guard let payloadQuestions = payload?.questions, !payloadQuestions.isEmpty else {
            submitError = "This duel's questions didn't come through. Try again from the hub."
            return
        }
        questions = payloadQuestions
        // Guard (audit R21): every question's word + choices must
        // resolve in the local pack. A missing word leaves a question
        // with no target, and the player could never solve it to
        // advance. Show the error instead of dealing a broken game.
        let packIDs = Set(byId.keys)
        guard questions.allSatisfy({ q in
            (q.word.map { packIDs.contains($0) } ?? false)
                && q.choices.allSatisfy { packIDs.contains($0) }
        }) else {
            submitError = "This duel's questions didn't come through. Try again from the hub."
            questions = []
            return
        }
        startTime = Date()
        playTarget()
    }

    private func playTarget() {
        guard let word = targetWord else { return }
        if word.hasAudio == true, !word.audioUrl.isEmpty {
            DuelAudio.play(audioUrl: word.audioUrl)
        } else {
            NepaliSpeaker.say(nepali: word.devanagari, romanized: word.romanized)
        }
    }

    private func answer(_ option: Word) {
        guard !solved, let target = targetWord else { return }
        if option.id == target.id {
            if wrongIDs.isEmpty {
                cleanCorrect += 1
                QuizMissed.noteMastered(target.id)
            }
            QuizDing.play()
            solved = true
        } else {
            wrongIDs.insert(option.id)
            QuizMissed.noteMiss(target.id)
            QuizBuzz.play()
        }
    }

    private func next() {
        // Guard: a double-tap on "Next question" on the last
        // question used to run finish() twice and POST the result
        // twice. finish() has the same guard.
        guard !finished else { return }
        index += 1
        wrongIDs = []
        solved = false
        if index >= questions.count {
            finish()
        } else {
            playTarget()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        finalTimeMs = Int(Date().timeIntervalSince(startTime ?? Date()) * 1000)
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
                    childId: childId, gameId: game.id, score: cleanCorrect, timeMs: finalTimeMs ?? 0)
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
