import SwiftUI
import AVFoundation

/// Places Quiz duel — both players answer the SAME server-issued
/// questions (8 places, 4 choices each), and the server compares
/// clean correct answers, then time.
///
/// - "Which place is in {province} Province?" — tap the place
///   name from 4 choices. One question at a time, in server
///   order. A wrong tap marks the question missed — the kid picks
///   again to move on, but only a clean first-try answer scores.
///   A correct answer plays the place's name and shows its fact.
/// - Score = clean first-try correct (0–8). Time = elapsed ms
///   from the first question shown to the last answer.
/// - No XP per answer, no best score — the only XP is the
///   +10/+2/+5 claimed after. Missed places do NOT go to Shaky
///   Words (the solo quiz already excludes them).
/// - Premium at BOTH doors (Som's final rule, 2026-11-13): a free
///   account can neither start one nor play one it was invited to.
///   The hub enforces that before this view ever opens.
struct PlacesQuizDuelView: View {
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

    private var placeById: [String: MapPlace] {
        Dictionary(uniqueKeysWithValues: MAP_PLACES.map { ($0.id, $0) })
    }

    private var currentQuestion: FriendGameQuestion? {
        index < questions.count ? questions[index] : nil
    }

    private var targetPlace: MapPlace? {
        guard let placeId = currentQuestion?.place else { return nil }
        return placeById[placeId]
    }

    private var options: [MapPlace] {
        guard let choices = currentQuestion?.choices else { return [] }
        return choices.compactMap { placeById[$0] }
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
                    Text("🗺️ Question \(index + 1) of \(questions.count) · vs \(opponentName)")
                        .font(.title3).bold()
                    if let place = targetPlace {
                        Text("Which place is in \(provinceName(for: place.province)) Province?")
                            .font(.title3).bold()
                            .multilineTextAlignment(.center)
                    }
                    Text(wrongIDs.isEmpty ? "⭐ Clean = +1" : "😅 Missed — no point this one")
                        .font(.headline)
                        .foregroundStyle(wrongIDs.isEmpty ? .green : .orange)
                    ForEach(options) { place in
                        Button(action: { answer(place) }) {
                            HStack {
                                Text("\(place.visual) \(place.name)").font(.headline)
                                Spacer()
                                if solved && place.id == targetPlace?.id { Text("✅") }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity)
                            .background(solved && place.id == targetPlace?.id ? Color.green.opacity(0.15) : Color(.secondarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        .disabled(solved)
                    }
                    if solved, let place = targetPlace {
                        Text(place.fact)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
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

    private func provinceName(for provinceID: String) -> String {
        MAP_PROVINCES.first { $0.id == provinceID }?.name ?? provinceID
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
        // Guard (audit R21): every question's place + choices must
        // resolve in the local map data. A missing place leaves a
        // question with no target. Show the error instead of dealing
        // a broken game.
        guard questions.allSatisfy({ q in
            (q.place.map { placeById[$0] != nil } ?? false)
                && q.choices.allSatisfy { placeById[$0] != nil }
        }) else {
            submitError = "This duel's questions didn't come through. Try again from the hub."
            questions = []
            return
        }
        startTime = Date()
    }

    private func answer(_ place: MapPlace) {
        guard !solved, let target = targetPlace else { return }
        if place.id == target.id {
            if wrongIDs.isEmpty {
                cleanCorrect += 1
            }
            DuelAudio.play(audioUrl: "/audio/map/\(target.id)_name_np.m4a")
            QuizDing.play()
            solved = true
        } else {
            wrongIDs.insert(place.id)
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
