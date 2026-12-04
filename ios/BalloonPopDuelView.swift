import SwiftUI
import AVFoundation

/// Balloon Pop duel — both players pop the SAME server-issued
/// rounds (8 rounds, 5 balloons each), and the server compares
/// clean pops, then time.
///
/// - The SAME mechanics as solo Balloon Pop: the round's 5
///   balloons (the target + 4 distractors) float up from below
///   on a 0.1s tick and loop back to the bottom when they leave
///   the top, so the target is always reachable. Hear the target
///   word, pop the balloon showing it. A wrong pop marks the
///   round missed — the balloon wobbles and dims, the kid pops
///   again to move on, but only a clean first-try pop scores.
/// - Score = clean rounds (0–8). Time = elapsed ms from the first
///   round shown to the last pop.
/// - No XP per pop, no daily paid-game cap, no best score — the
///   only XP is the +10/+2/+5 claimed after.
/// - Free tier: Balloon Pop duels are one of the three free friend
///   games, so any signed-in learner can play one.
struct BalloonPopDuelView: View {
    let game: FriendGame
    let pack: ContentPack?
    let onDone: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var rounds: [FriendGameQuestion] = []
    @State private var index = 0
    @State private var wrongIDs: Set<String> = []
    @State private var poppedID: String?
    @State private var cleanPops = 0
    @State private var startTime: Date?
    @State private var finished = false
    @State private var submitting = false
    @State private var submitError: String?
    @State private var resultGame: FriendGame?
    // The run's time, frozen at finish() so a retry re-sends the
    // same score + time instead of a longer one.
    @State private var finalTimeMs: Int?
    // Floating balloons, solo-style: the round's 5 choices drift
    // up from below and loop back to the bottom when they leave
    // the top, so the target is always reachable.
    @State private var balloons: [PopBalloon] = []
    @State private var particles: [PopParticle] = []
    @State private var tickTimer: Timer?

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

    private var currentRound: FriendGameQuestion? {
        index < rounds.count ? rounds[index] : nil
    }

    private var targetWord: Word? {
        guard let wordId = currentRound?.word else { return nil }
        return byId[wordId]
    }

    private var choiceWords: [Word] {
        guard let choices = currentRound?.choices else { return [] }
        return choices.compactMap { byId[$0] }
    }

    private let balloonColors: [Color] = [.red, .blue, .green, .orange, .purple]

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                if rounds.isEmpty {
                    ProgressView("Loading the rounds…")
                        .padding()
                } else if finished {
                    Text("All done! 🎉").font(.title2).bold()
                    Text("You popped \(cleanPops)/\(rounds.count) clean.")
                        .foregroundStyle(.secondary)
                    if submitting { ProgressView("Sending your score…") }
                } else {
                    Text("🎈 Round \(index + 1) of \(rounds.count) · vs \(opponentName)")
                        .font(.title3).bold()
                    if let t = targetWord {
                        Text("Pop: \(t.devanagari)")
                            .font(.title2).bold()
                    }
                    Button(action: { playTarget() }) {
                        Label("Hear it again", systemImage: "speaker.wave.2.fill")
                            .font(.headline)
                    }
                    .buttonStyle(.bordered)
                    Text(wrongIDs.isEmpty ? "⭐ Clean = +1" : "😅 Missed — no point this round")
                        .font(.headline)
                        .foregroundStyle(wrongIDs.isEmpty ? .green : .orange)
                    GeometryReader { geo in
                        ZStack {
                            ForEach(balloons) { balloon in
                                duelBalloonView(balloon)
                                    .position(x: balloon.x * geo.size.width,
                                              y: balloon.y * geo.size.height)
                                    .onTapGesture { tapBalloon(balloon) }
                                    .opacity(wrongIDs.contains(balloon.word.id) ? 0.45 : 1.0)
                            }
                            ForEach(particles) { p in
                                Circle()
                                    .fill(p.color)
                                    .frame(width: 10, height: 10)
                                    .opacity(p.life)
                                    .position(x: p.x * geo.size.width,
                                              y: p.y * geo.size.height)
                            }
                        }
                        .drawingGroup()
                    }
                    .frame(height: 440)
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
        .onDisappear { stopTimers() }
        .sheet(item: $resultGame, onDismiss: { dismiss() }) { g in
            FriendGameResultView(game: g, pack: pack, onDone: onDone)
        }
    }

    /// One floating duel balloon: the solo game's balloon body
    /// (ellipse + shine + picture + Devanagari + knot + string),
    /// with the solo wobble when it's a wrong pop. Position comes
    /// from the balloon's x/y in the playfield, not a grid.
    private func duelBalloonView(_ balloon: PopBalloon) -> some View {
        VStack(spacing: 0) {
            ZStack {
                Ellipse()
                    .fill(balloon.color)
                    .frame(width: 96, height: 118)
                    .shadow(radius: 3)
                Ellipse()
                    .fill(.white.opacity(0.35))
                    .frame(width: 20, height: 30)
                    .offset(x: -22, y: -28)
                    .rotationEffect(.degrees(-20))
                VStack(spacing: 4) {
                    if let imagePath = balloon.word.image,
                       let url = URL(string: GharAPI.baseURLString + imagePath) {
                        AsyncImage(url: url) { phase in
                            if case .success(let image) = phase {
                                image.resizable().scaledToFill()
                            } else {
                                Color.clear
                            }
                        }
                        .frame(width: 44, height: 44)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(.white.opacity(0.7), lineWidth: 2))
                    }
                    Text(balloon.word.devanagari)
                        .font(.headline).bold()
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 84)
                        .shadow(radius: 2)
                }
            }
            BalloonKnot()
                .fill(balloon.color)
                .frame(width: 14, height: 10)
                .offset(y: -2)
            Rectangle()
                .fill(.gray.opacity(0.6))
                .frame(width: 2, height: 36)
        }
        .rotationEffect(.degrees(balloon.wobbling ? 12 : 0))
        .animation(.easeInOut(duration: 0.12), value: balloon.wobbling)
    }

    private func setup() async {
        guard rounds.isEmpty else { return }
        // The hub list doesn't carry the game's state — the server
        // only sends `state` on the detail fetch — so the second
        // player opens with a stateless game. Fetch the detail when
        // the payload is missing; the creator's game already has
        // it, so no call there.
        var payload = game.state?.payload
        if payload?.rounds == nil || payload?.rounds?.isEmpty == true {
            if let fresh = try? await FriendGamesAPI.get(childId: childId, gameId: game.id) {
                payload = fresh.state?.payload
            }
        }
        guard let payloadRounds = payload?.rounds, !payloadRounds.isEmpty else {
            submitError = "This duel's rounds didn't come through. Try again from the hub."
            return
        }
        rounds = payloadRounds
        // Guard (audit R21): every round's word + choices must resolve
        // in the local pack. A missing word leaves a round with no
        // target and no balloons to pop. Show the error instead of
        // dealing a broken game.
        let packIDs = Set(byId.keys)
        guard rounds.allSatisfy({ r in
            (r.word.map { packIDs.contains($0) } ?? false)
                && r.choices.allSatisfy { packIDs.contains($0) }
        }) else {
            submitError = "This duel's rounds didn't come through. Try again from the hub."
            rounds = []
            return
        }
        startTime = Date()
        spawnRoundBalloons()
        startTimers()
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

    /// Spawn the round's 5 choices as floating balloons, solo-
    /// style: spread down the playfield so they're visible at
    /// once, each drifting up at its own speed. A balloon that
    /// floats off the top loops back to the bottom with the SAME
    /// word, so the round's choices are always reachable.
    private func spawnRoundBalloons() {
        balloons = []
        particles = []
        for (i, word) in choiceWords.enumerated() {
            balloons.append(PopBalloon(
                word: word,
                x: Double.random(in: 0.12...0.88),
                y: Double.random(in: 0.15...0.95),
                speed: Double.random(in: 0.10...0.20),
                color: balloonColors[i % balloonColors.count]
            ))
        }
    }

    /// Solo's tick, 10fps: float balloons up, loop any that leave
    /// the top back to the bottom (same word), fly particles.
    private func tick() {
        guard !finished else { return }
        let dt = 0.1
        for i in balloons.indices {
            balloons[i].y -= balloons[i].speed * dt
            if balloons[i].y < -0.25 {
                balloons[i].y = 1.15
                balloons[i].x = Double.random(in: 0.12...0.88)
            }
        }
        for i in particles.indices {
            particles[i].x += particles[i].vx * dt
            particles[i].y += particles[i].vy * dt
            particles[i].vy += 0.6 * dt
            particles[i].life -= dt * 2.2
        }
        particles.removeAll(where: { $0.life <= 0 })
    }

    private func startTimers() {
        stopTimers()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in tick() }
    }

    private func stopTimers() {
        tickTimer?.invalidate(); tickTimer = nil
    }

    private func tapBalloon(_ balloon: PopBalloon) {
        guard !finished, poppedID == nil, let target = targetWord else { return }
        guard let i = balloons.firstIndex(where: { $0.id == balloon.id }) else { return }
        if balloon.word.id == target.id {
            if wrongIDs.isEmpty {
                cleanPops += 1
            }
            poppedID = balloon.word.id
            popBalloon(at: i)
            QuizDing.play()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                next()
            }
        } else {
            wrongIDs.insert(balloon.word.id)
            QuizBuzz.play()
            balloons[i].wobbling = true
            let id = balloon.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                if let j = balloons.firstIndex(where: { $0.id == id }) {
                    balloons[j].wobbling = false
                }
            }
        }
    }

    /// Pop the balloon: sound + a burst of particles, then it's
    /// gone — the round advances on the 0.7s delay in tapBalloon.
    private func popBalloon(at i: Int) {
        let balloon = balloons[i]
        PopSound.play()
        for _ in 0..<10 {
            let angle = Double.random(in: 0...(2 * .pi))
            let speed = Double.random(in: 0.15...0.45)
            particles.append(PopParticle(
                x: balloon.x, y: balloon.y,
                vx: cos(angle) * speed, vy: sin(angle) * speed,
                life: 1.0, color: balloon.color
            ))
        }
        balloons.remove(at: i)
    }

    private func next() {
        index += 1
        wrongIDs = []
        poppedID = nil
        if index >= rounds.count {
            finish()
        } else {
            spawnRoundBalloons()
            playTarget()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        stopTimers()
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
                    childId: childId, gameId: game.id, score: cleanPops, timeMs: finalTimeMs ?? 0)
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
