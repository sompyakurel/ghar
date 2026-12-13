import SwiftUI
import UIKit
import AVFoundation

// MARK: - Synthesized balloon pop sound

/// A short balloon pop, synthesized with AVAudioEngine — no audio file needed.
enum PopSound {
    private static var engine: AVAudioEngine?
    private static var player: AVAudioPlayerNode?
    private static var observersInstalled = false
    private static let lock = NSLock()
    private static let cachedBuffer: AVAudioPCMBuffer? = {
        let sampleRate = 44100.0
        let duration = 0.14
        let frames = Int(sampleRate * duration)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard let data = buffer.floatChannelData?[0] else { return nil }
        for i in 0..<frames {
            let t = Double(i) / sampleRate
            let p = t / duration
            // pitch drops 700 -> 180 Hz, amplitude decays hard = "pop!"
            let freq = 700.0 * pow(180.0 / 700.0, p)
            let env = exp(-p * 14.0)
            // a little click at the very start
            let click = p < 0.08 ? (Double.random(in: -1...1) * (1 - p / 0.08)) : 0
            data[i] = Float((sin(2 * .pi * freq * t) * env * 0.7) + click * 0.25)
        }
        return buffer
    }()

    private static func resetEngineLocked() {
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
    }

    private static func installObserversLocked() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { _ in
            lock.lock()
            resetEngineLocked()
            lock.unlock()
        }
        nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { _ in
            lock.lock()
            resetEngineLocked()
            lock.unlock()
        }
    }

    private static func ensureRunningLocked() -> AVAudioPlayerNode? {
        installObserversLocked()
        if let e = engine, let p = player {
            if !e.isRunning {
                do {
                    try e.start()
                } catch {
                    resetEngineLocked()
                }
            }
            if let e = engine, e.isRunning { return p }
        }
        let e = AVAudioEngine()
        let p = AVAudioPlayerNode()
        e.attach(p)
        // Explicit mono format: the scheduled buffer is mono, and the
        // mixer must agree on the channel count or it throws.
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1) else { return nil }
        e.connect(p, to: e.mainMixerNode, format: format)
        do {
            try e.start()
            engine = e
            player = p
            return p
        } catch {
            return nil
        }
    }

    static func play() {
        // a physical pop feel to go with the sound
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        guard let buffer = cachedBuffer else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let p = ensureRunningLocked(), let e = engine, e.isRunning else { return }
        p.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
        if !p.isPlaying { p.play() }
    }
}

// MARK: - Models

struct PopBalloon: Identifiable {
    let id = UUID()
    var word: Word
    var x: Double        // 0-1 across the screen
    var y: Double        // 0-1; 1.15 = below, -0.25 = gone above
    var speed: Double    // y units per second
    var color: Color
    var wobbling = false
}

struct PopParticle: Identifiable {
    let id = UUID()
    var x: Double
    var y: Double
    var vx: Double
    var vy: Double
    var life: Double     // 1 -> 0
    var color: Color
}

// MARK: - Balloon Pop game

/// Hear the Nepali word, pop the balloon showing it. 60-second rounds,
/// +2 XP per pop. The "reward game" after missions and lessons.
struct BalloonPopView: View {
    let words: [Word]

    @AppStorage("ghar.xp.total") private var totalXP = 0
    @AppStorage("ghar.balloon.best") private var bestScore = 0
    // Daily cap (audit #7, 2026-12-04): the 3-paid-games/day cap is
    // shared with the server via SoloGameRewards, so the web and the
    // app draw from the same cap. Was local-only (ghar.balloon.day /
    // ghar.balloon.paid) before — the web had its own separate cap.
    @Environment(\.dismiss) private var dismiss

    enum Phase { case ready, playing, done }
    @State private var phase: Phase = .ready
    @State private var balloons: [PopBalloon] = []
    @State private var particles: [PopParticle] = []
    @State private var target: Word?
    @State private var score = 0
    @State private var xpEarned = 0
    // Whether THIS game pays XP (decided in startGame: first 3 games
    // of the day pay, later ones are just for fun).
    @State private var gamePaid = false
    /// Wrong-tap penalty (Som's call 2026-10-19, after his cousin gamed
    /// the game by mashing every balloon): a wrong tap costs 3 seconds
    /// and drops the current target's pop from +2 XP to +1.
    @State private var targetMissed = false
    @State private var penaltyFlash = false
    @State private var timeLeft = 60
    @State private var secondsSinceTarget = 0
    @State private var audioPlayer: AVPlayer?
    @State private var tickTimer: Timer?
    @State private var secondTimer: Timer?
    @AppStorage("ghar.balloon.audioOnly") private var audioOnly = false
    @State private var combo = 0
    @State private var comboBanner: String?
    @State private var penaltyGen = 0
    // SharePlay race: host picks targets/balloons and runs the clock;
    // first phone to pop the target scores. Solo untouched offline.
    @ObservedObject private var sharePlay = BalloonSharePlayManager.shared
    @State private var hostScore = 0
    @State private var guestScore = 0
    private var myScore: Int { sharePlay.isInitiator ? hostScore : guestScore }
    private var theirScore: Int { sharePlay.isInitiator ? guestScore : hostScore }

    private static let imageCache = NSCache<NSString, UIImage>()

    private static func cachedWordImage(for imagePath: String) -> UIImage? {
        let key = imagePath as NSString
        if let hit = imageCache.object(forKey: key) { return hit }
        guard let url = URL(string: GharAPI.baseURLString + imagePath),
              url.isFileURL,
              let img = UIImage(contentsOfFile: url.path) else { return nil }
        imageCache.setObject(img, forKey: key)
        return img
    }

    private let roundSeconds = 60
    private let xpPerPop = 2
    private let maxPaidPerDay = 3
    private let balloonColors: [Color] = [.red, .blue, .green, .orange, .purple, .pink]

    /// Only words with pictures — the game is hear-it, find-the-picture.
    private var playable: [Word] {
        words.filter { $0.image != nil }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                skyBackground
                if phase == .ready {
                    readyView
                } else if phase == .playing {
                    gameView
                } else {
                    doneView
                }
            }
            .navigationTitle("Balloon Pop 🎈")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { stopTimers(); audioPlayer?.pause(); dismiss() }
                }
            }
            .onDisappear { stopTimers(); audioPlayer?.pause(); sharePlay.teardown() }
        }
        .onAppear { wireSharePlay() }
    }

    private func wireSharePlay() {
        sharePlay.isGameVisible = true
        sharePlay.onRemoteMessage = { msg in
            switch msg.kind {
            case "start":
                if sharePlay.isInitiator { startGame() }
            case "round":
                guard !sharePlay.isInitiator,
                      let targetId = msg.targetId,
                      let ids = msg.balloonWordIds else { return }
                let byId = Dictionary(playable.map { ($0.id, $0) },
                                      uniquingKeysWith: { first, _ in first })
                guard let t = byId[targetId] else { return }
                hostScore = msg.hostScore ?? hostScore
                guestScore = msg.guestScore ?? guestScore
                if let tl = msg.timeLeft { timeLeft = tl }
                target = t
                targetMissed = false
                secondsSinceTarget = 0
                balloons = ids.compactMap { byId[$0] }.map {
                    PopBalloon(word: $0, x: Double.random(in: 0.12...0.88),
                               y: Double.random(in: 0.15...0.95),
                               speed: Double.random(in: 0.10...0.20),
                               color: balloonColors.randomElement()!)
                }
                if phase != .playing {
                    phase = .playing
                    startTimers()
                }
                playTarget()
            case "pop":
                // Guest popped the target first; host validates + scores.
                guard sharePlay.isInitiator, phase == .playing,
                      msg.targetId == target?.id else { return }
                guestScore += 1
                score = hostScore
                PopSound.play()
                nextRound()
            case "penalty":
                guard sharePlay.isInitiator, phase == .playing else { return }
                timeLeft = max(0, timeLeft - 3)
                broadcastTime()
                if timeLeft <= 0 { endGame() }
            case "time":
                if !sharePlay.isInitiator, let tl = msg.timeLeft { timeLeft = tl }
            case "end":
                guard !sharePlay.isInitiator else { return }
                hostScore = msg.hostScore ?? hostScore
                guestScore = msg.guestScore ?? guestScore
                stopTimers()
                audioPlayer?.pause()
                phase = .done
                WinFanfare.play()
            default:
                break
            }
        }
        sharePlay.listen()
    }

    private func broadcastRound() {
        guard sharePlay.isConnected, sharePlay.isInitiator, let t = target else { return }
        sharePlay.send(BalloonSharePlayMessage(
            kind: "round", sender: "host", targetId: t.id,
            balloonWordIds: balloons.map { $0.word.id },
            hostScore: hostScore, guestScore: guestScore, timeLeft: timeLeft))
    }

    private func broadcastTime() {
        guard sharePlay.isConnected, sharePlay.isInitiator else { return }
        sharePlay.send(BalloonSharePlayMessage(
            kind: "time", sender: "host", hostScore: hostScore,
            guestScore: guestScore, timeLeft: timeLeft))
    }

    /// Host: fresh target + balloon set for both phones.
    private func nextRound() {
        balloons = []
        for _ in 0..<4 { spawnBalloon(initial: true) }
        newTarget()
        broadcastRound()
    }

    // MARK: - Screens

    private var skyBackground: some View {
        LinearGradient(colors: [.cyan.opacity(0.25), .blue.opacity(0.12)],
                       startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea()
    }

    private var readyView: some View {
        VStack(spacing: 20) {
            Text("🎈")
                .font(.system(size: 90))
            Text("Hear the word.\nPop its balloon!")
                .font(.title2).bold()
                .multilineTextAlignment(.center)
            Text("Wrong pops cost 3 seconds! ⏱")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Toggle("🎧 Audio-Only Immersion (hide word hint)", isOn: $audioOnly)
                .font(.subheadline)
                .padding(.horizontal, 24)
            if bestScore > 0 {
                Text("Best: \(bestScore) pops")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
            Button("Start!") { startGame() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .font(.title3)
            Button {
                if sharePlay.isConnected { sharePlay.leave() }
                else { sharePlay.startSharePlay() }
            } label: {
                Label(sharePlay.isConnected ? "Live on FaceTime" : "Race on FaceTime",
                      systemImage: sharePlay.isConnected ? "video.fill" : "shareplay")
            }
            .buttonStyle(.bordered)
            .tint(sharePlay.isConnected ? .green : .blue)
            if let spMsg = sharePlay.infoMessage {
                Text(spMsg)
                    .font(.caption2)
                    .foregroundStyle(sharePlay.isConnected ? .green : .secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
        }
        .padding()
    }

    private var gameView: some View {
        VStack(spacing: 0) {
            hudRow
            GeometryReader { geo in
                ZStack {
                    ForEach(balloons) { balloon in
                        balloonView(balloon)
                            .position(x: balloon.x * geo.size.width,
                                      y: balloon.y * geo.size.height)
                            .onTapGesture { tapBalloon(balloon) }
                    }
                    ForEach(particles) { p in
                        Circle()
                            .fill(p.color)
                            .frame(width: 10, height: 10)
                            .opacity(p.life)
                            .position(x: p.x * geo.size.width,
                                      y: p.y * geo.size.height)
                    }
                    if let comboBanner {
                        Text(comboBanner)
                            .font(.title3.bold())
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                            .foregroundStyle(.orange)
                            .position(x: geo.size.width / 2, y: 36)
                            .allowsHitTesting(false)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
            }
            replayRow
        }
    }

    private var hudRow: some View {
        HStack {
            Text(sharePlay.isConnected ? "🎈 You \(myScore) · Them \(theirScore)" : "🎈 \(score)")
                .font(.title2).bold()
            Spacer()
            if let t = target {
                Text(audioOnly ? "🎧 Listen & Pop!" : "Pop: \(t.devanagari)")
                    .font(.headline)
                    .foregroundStyle(audioOnly ? .orange : .secondary)
            }
            Spacer()
            Text("⏱ \(timeLeft)")
                .font(.title2).bold()
                .foregroundStyle(penaltyFlash || timeLeft <= 10 ? .red : .primary)
            if penaltyFlash {
                Text("-3s")
                    .font(.headline).bold()
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private var replayRow: some View {
        Button(action: playTarget) {
            Label("Hear it again", systemImage: "speaker.wave.2.fill")
        }
        .buttonStyle(.bordered)
        .padding(.bottom, 8)
    }

    private var doneView: some View {
        VStack(spacing: 16) {
            Text("⏰ Time's up!")
                .font(.largeTitle).bold()
            Text(sharePlay.isConnected
                 ? (myScore > theirScore ? "🏆 You win \(myScore)–\(theirScore)!"
                    : myScore < theirScore ? "🎈 They win \(theirScore)–\(myScore)!"
                    : "🤝 Tie \(myScore)–\(theirScore)!")
                 : "🎈 \(score) pops")
                .font(.title)
            if score >= bestScore && score > 0 {
                Text("New best! 🏆")
                    .font(.headline)
                    .foregroundStyle(.orange)
            } else if bestScore > 0 {
                Text("Best: \(bestScore)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if !sharePlay.isConnected {
                Text("+\(xpEarned) XP")
                    .font(.headline)
                    .foregroundStyle(.green)
            }
            HStack(spacing: 16) {
                Button("Play again") { startGame() }
                    .buttonStyle(.borderedProminent)
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
            }
        }
        .padding()
    }

    // MARK: - Balloon rendering

    private func balloonView(_ balloon: PopBalloon) -> some View {
        VStack(spacing: 0) {
            ZStack {
                // the balloon body
                Ellipse()
                    .fill(balloon.color)
                    .frame(width: 104, height: 128)
                    .shadow(radius: 3)
                // shine
                Ellipse()
                    .fill(.white.opacity(0.35))
                    .frame(width: 22, height: 34)
                    .offset(x: -24, y: -30)
                    .rotationEffect(.degrees(-20))
                // picture (when it loads) + the word, ALWAYS —
                // the word must never be invisible.
                VStack(spacing: 4) {
                    balloonPicture(balloon.word)
                    Text(balloon.word.devanagari)
                        .font(.headline).bold()
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 90)
                        .shadow(radius: 2)
                }
            }
            // knot + string
            BalloonKnot()
                .fill(balloon.color)
                .frame(width: 14, height: 10)
                .offset(y: -2)
            Rectangle()
                .fill(.gray.opacity(0.6))
                .frame(width: 2, height: 44)
        }
        .rotationEffect(.degrees(balloon.wobbling ? 12 : 0))
        .animation(.easeInOut(duration: 0.12), value: balloon.wobbling)
    }

    @ViewBuilder
    private func balloonPicture(_ word: Word) -> some View {
        if let imagePath = word.image {
            if let uiImage = Self.cachedWordImage(for: imagePath) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 48, height: 48)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(.white.opacity(0.7), lineWidth: 2))
            } else if let url = URL(string: GharAPI.baseURLString + imagePath) {
                AsyncImage(url: url) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFill()
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 48, height: 48)
                .clipShape(Circle())
                .overlay(Circle().stroke(.white.opacity(0.7), lineWidth: 2))
            }
        }
    }

    // MARK: - Game logic

    private func startGame() {
        guard !playable.isEmpty else { return }
        if sharePlay.isConnected && !sharePlay.isInitiator {
            sharePlay.send(BalloonSharePlayMessage(kind: "start", sender: "guest"))
            return
        }
        score = 0
        hostScore = 0
        guestScore = 0
        xpEarned = 0
        combo = 0
        comboBanner = nil
        // First 3 games of the day pay XP; later games are just for fun.
        // (A started game counts toward the 3, so quitting mid-game
        // doesn't let the cap be dodged.) The slot is claimed in
        // SoloGameRewards, so the web sees this game as used too.
        gamePaid = sharePlay.isConnected ? false
            : SoloGameRewards.claimPaidGame(game: "balloon", maxPaidGames: maxPaidPerDay)
        timeLeft = roundSeconds
        particles = []
        balloons = []
        for _ in 0..<4 { spawnBalloon(initial: true) }
        phase = .playing
        startTimers()
        newTarget()
        broadcastRound()
    }

    private func endGame() {
        stopTimers()
        audioPlayer?.pause()
        if sharePlay.isConnected && sharePlay.isInitiator {
            sharePlay.send(BalloonSharePlayMessage(
                kind: "end", sender: "host", hostScore: hostScore,
                guestScore: guestScore, timeLeft: 0))
        }
        if !sharePlay.isConnected && score > bestScore { bestScore = score }
        // Record the per-pop XP against the shared daily cap, so the
        // web sees what this game paid (audit #7). The XP is already
        // in totalXP (added per pop); recordXP only updates the cap.
        if !sharePlay.isConnected {
            SoloGameRewards.recordXP(game: "balloon", xp: xpEarned)
        }
        phase = .done
        WinFanfare.play()
    }

    private func newTarget() {
        guard !playable.isEmpty else { return }
        var pick = playable.randomElement()!
        if let t = target, playable.count > 1 {
            while pick.id == t.id { pick = playable.randomElement()! }
        }
        target = pick
        targetMissed = false
        secondsSinceTarget = 0
        ensureTargetVisible()
        playTarget()
    }

    /// The target word must ALWAYS be on screen. Balloons float off the
    /// top and get replaced with random words, so re-plant the target
    /// onto a random balloon whenever it's missing.
    private func ensureTargetVisible() {
        guard let t = target, !balloons.isEmpty else { return }
        if !balloons.contains(where: { $0.word.id == t.id }),
           let i = balloons.indices.randomElement() {
            balloons[i].word = t
        }
    }

    private func playTarget() {
        guard let t = target else { return }
        let base = GharAPI.baseURLString.hasSuffix("/")
            ? String(GharAPI.baseURLString.dropLast())
            : GharAPI.baseURLString
        let path = t.audioUrl.hasPrefix("/") ? t.audioUrl : "/" + t.audioUrl
        if (t.hasAudio ?? true), !t.audioUrl.isEmpty,
           let url = URL(string: base + path),
           (!url.isFileURL || FileManager.default.fileExists(atPath: url.path)) {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default)
            try? session.setActive(true)
            audioPlayer?.pause() // fast pops: don't stack word clips
            audioPlayer = AVPlayer(url: url)
            audioPlayer?.play()
        } else {
            NepaliSpeaker.say(nepali: t.devanagari, romanized: t.romanized)
        }
    }

    private func spawnBalloon(initial: Bool) {
        guard !playable.isEmpty else { return }
        let word = playable.randomElement()!
        balloons.append(PopBalloon(
            word: word,
            x: Double.random(in: 0.12...0.88),
            y: initial ? Double.random(in: 0.15...0.95) : 1.15,
            speed: Double.random(in: 0.10...0.20),
            color: balloonColors.randomElement()!
        ))
    }

    private func tapBalloon(_ balloon: PopBalloon) {
        guard phase == .playing, let t = target else { return }
        guard let i = balloons.firstIndex(where: { $0.id == balloon.id }) else { return }
        if balloon.word.id == t.id {
            if sharePlay.isConnected && !sharePlay.isInitiator {
                // Guest: host validates and scores; round broadcast
                // replaces the balloons on both phones.
                PopSound.play()
                balloons.remove(at: i)
                sharePlay.send(BalloonSharePlayMessage(
                    kind: "pop", sender: "guest", targetId: t.id))
                return
            }
            // POP!
            popBalloon(at: i)
        } else {
            // Wrong one: buzz + haptic vibration, -3 seconds, and half XP.
            QuizBuzz.play()
            targetMissed = true
            combo = 0
            QuizMissed.noteMiss(t.id)
            if sharePlay.isConnected && !sharePlay.isInitiator {
                sharePlay.send(BalloonSharePlayMessage(kind: "penalty", sender: "guest"))
            } else {
                timeLeft = max(0, timeLeft - 3)
                broadcastTime()
            }
            penaltyFlash = true
            penaltyGen += 1
            let pGen = penaltyGen
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                if penaltyGen == pGen { penaltyFlash = false }
            }
            if timeLeft <= 0 { endGame(); return }
            // wobble it
            balloons[i].wobbling = true
            let id = balloon.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                if let j = balloons.firstIndex(where: { $0.id == id }) {
                    balloons[j].wobbling = false
                }
            }
        }
    }

    private func popBalloon(at i: Int) {
        let balloon = balloons[i]
        PopSound.play()
        // burst particles
        for _ in 0..<10 {
            let angle = Double.random(in: 0...(2 * .pi))
            let speed = Double.random(in: 0.15...0.45)
            particles.append(PopParticle(
                x: balloon.x, y: balloon.y,
                vx: cos(angle) * speed, vy: sin(angle) * speed,
                life: 1.0, color: balloon.color
            ))
        }
        score += 1
        if sharePlay.isConnected { hostScore = score }
        if !targetMissed {
            combo += 1
            QuizMissed.noteMastered(balloon.word.id)
            if combo == 3 || combo == 5 || (combo >= 8 && combo % 3 == 2) {
                let praise = combo >= 8 ? "🏆 गजब! \(combo)×"
                    : combo >= 5 ? "⭐ अति राम्रो! \(combo)×"
                    : "🔥 स्याबास! \(combo)×"
                withAnimation(.spring(response: 0.3)) { comboBanner = praise }
                let captured = combo
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    if combo == captured {
                        withAnimation(.easeOut(duration: 0.25)) { comboBanner = nil }
                    }
                }
            }
        }
        let xp = gamePaid ? (targetMissed ? 1 : xpPerPop) : 0
        xpEarned += xp
        totalXP += xp
        balloons.remove(at: i)
        if sharePlay.isConnected {
            nextRound()
        } else {
            spawnBalloon(initial: false)
            newTarget()
        }
    }

    // MARK: - Timers

    private func startTimers() {
        stopTimers()
        // Smooth 60fps balloon & particle motion (cached UIImages + no drawingGroup).
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { _ in tick() }
        secondTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            if sharePlay.isConnected && !sharePlay.isInitiator {
                // Host clock is authoritative; guest only repeats audio.
                secondsSinceTarget += 1
                if secondsSinceTarget >= 6 {
                    secondsSinceTarget = 0
                    playTarget()
                }
                return
            }
            timeLeft -= 1
            broadcastTime()
            // Haven't popped it? The word repeats itself every 6 seconds
            // until you get it — no getting stuck.
            secondsSinceTarget += 1
            if secondsSinceTarget >= 6 {
                secondsSinceTarget = 0
                playTarget()
            }
            if timeLeft <= 0 { endGame() }
        }
    }

    private func stopTimers() {
        tickTimer?.invalidate(); tickTimer = nil
        secondTimer?.invalidate(); secondTimer = nil
    }

    private func tick() {
        guard phase == .playing else { return }
        let dt = 1.0 / 60.0
        // float balloons up
        for i in balloons.indices {
            balloons[i].y -= balloons[i].speed * dt
        }
        if sharePlay.isConnected {
            // Keep the shared set: escaped balloons re-enter with
            // the same word so both phones keep the same choices.
            for i in balloons.indices where balloons[i].y < -0.25 {
                balloons[i].y = 1.15
                balloons[i].x = Double.random(in: 0.12...0.88)
            }
        } else {
            balloons.removeAll(where: { $0.y < -0.25 })
            while balloons.count < 4 { spawnBalloon(initial: false) }
            ensureTargetVisible()
        }
        // fly particles
        for i in particles.indices {
            particles[i].x += particles[i].vx * dt
            particles[i].y += particles[i].vy * dt
            particles[i].vy += 0.6 * dt   // slight gravity
            particles[i].life -= dt * 2.2
        }
        particles.removeAll(where: { $0.life <= 0 })
    }
}

// MARK: - BalloonKnot (the little triangle under the balloon)

struct BalloonKnot: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}
