import SwiftUI
import AVFoundation

/// Interactive "Talk to Suga" speaking game (My Ghar):
/// Suga picks 3 words (prioritizing words you taught him, then Shaky Words,
/// then pack vocabulary), speaks each word out loud, and invites the kid to
/// say it back with live voice waveform + Compare (Suga -> Me).
/// Pays +5 XP per finished round (capped at 3 paid rounds/day via SoloGameRewards).
struct TalkToSugaView: View {
    let words: [Word]
    let taughtIDs: Set<String>
    let parrotName: String

    @AppStorage("ghar.xp.total") private var totalXP = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var compare = SpeakCompare(wordID: "suga-talk")
    @StateObject private var sugaDriver = SugaRiveDriver()
    @State private var queue: [Word] = []
    @State private var index = 0
    @State private var permissionDenied = false
    @State private var showingSettingsGate = false
    @State private var introPlayTask: Task<Void, Never>?
    @State private var finished = false
    @State private var xpPaid = 0

    private var currentWord: Word? {
        guard index < queue.count else { return nil }
        return queue[index]
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if finished {
                    doneView
                } else if let word = currentWord {
                    roundView(word)
                } else {
                    ProgressView("Waking up \(parrotName)…")
                }
            }
            .padding()
            .navigationTitle("Talk to \(parrotName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        compare.cleanup()
                        dismiss()
                    }
                }
            }
            .onAppear { startSession() }
            .onDisappear {
                introPlayTask?.cancel()
                introPlayTask = nil
                compare.cleanup()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    introPlayTask?.cancel()
                    compare.cleanup()
                }
            }
            .sheet(isPresented: $showingSettingsGate) {
                ParentalGateView(
                    message: "Only a grown-up can open iPhone Settings. Press and hold the button below until it fills up.",
                    footer: "Settings stays behind a grown-up check."
                ) {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
        }
    }

    private func roundView(_ word: Word) -> some View {
        VStack(spacing: 18) {
            Text("Word \(index + 1) of \(queue.count)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            RiveSugaView(driver: sugaDriver, onTap: {
                guard !compare.isRecording else { return }
                playWord(word)
            })
                .frame(width: 136, height: 136)

            VStack(spacing: 4) {
                Text("\(parrotName) says:")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(word.devanagari)
                    .font(.system(size: 48, weight: .bold))
                Text("\(word.romanized) — \(word.english)")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }

            Button {
                playWord(word)
            } label: {
                Label("Hear \(parrotName)", systemImage: "speaker.wave.2.fill")
                    .font(.headline)
            }
            .buttonStyle(.bordered)
            .disabled(compare.isRecording)

            if permissionDenied {
                VStack(spacing: 8) {
                    Text("Microphone is off — turn it on in Settings to talk with \(parrotName).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Open Settings") {
                        showingSettingsGate = true
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                }
            }

            if compare.isRecording {
                VStack(spacing: 10) {
                    HStack(alignment: .center, spacing: 5) {
                        ForEach(Array(compare.levels.enumerated()), id: \.offset) { _, level in
                            Capsule()
                                .fill(Color.green.gradient)
                                .frame(width: 6, height: max(8, level * 42))
                                .animation(.easeOut(duration: 0.08), value: level)
                        }
                    }
                    .frame(height: 44)
                    Text("● Listening… \(Int(compare.elapsed))s")
                        .font(.headline)
                        .foregroundStyle(.green)
                    Button("Stop") { compare.stopRecording() }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.large)
                }
            } else if !compare.hasRecording {
                Button {
                    Task { await beginRecording() }
                } label: {
                    Label("Say it back!", systemImage: "mic.fill")
                        .font(.title3.bold())
                        .padding(.horizontal, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.large)
            } else {
                VStack(spacing: 12) {
                    Label("🦜 \(parrotName) loved that!", systemImage: "heart.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                    if let modelURL = resolvedAudioURL(for: word) {
                        Button {
                            compare.playCompare(modelURL: modelURL)
                        } label: {
                            Label("Compare: \(parrotName) → Me", systemImage: "waveform")
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button {
                            compare.playMe()
                        } label: {
                            Label("Hear me", systemImage: "play.fill")
                        }
                        .buttonStyle(.bordered)
                    }
                    HStack(spacing: 12) {
                        Button("Try again") { compare.reset() }
                            .buttonStyle(.bordered)
                        Button(index + 1 < queue.count ? "Next word →" : "Finish! 🎉") {
                            advance()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    }
                }
            }

            if let err = compare.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            Spacer()
            Text("Your voice stays on this phone — nothing is uploaded.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private var doneView: some View {
        VStack(spacing: 16) {
            RiveSugaView(driver: sugaDriver, onTap: { sugaDriver.celebrate() })
                .frame(width: 148, height: 148)
                .onAppear { sugaDriver.celebrate(duration: 2.2) }
            Text("\(parrotName) is so happy!")
                .font(.title2).bold()
            Text("You practiced \(queue.count) Nepali words out loud together.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if xpPaid > 0 {
                Text("⭐ +\(xpPaid) XP")
                    .font(.title3.bold())
                    .foregroundStyle(.orange)
            } else {
                Text("Daily XP limit reached — great practice!")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button("Talk again") { startSession() }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
            }
        }
        .padding()
    }

    private func startSession() {
        compare.reset()
        finished = false
        xpPaid = 0
        index = 0
        let audible = words.filter { ($0.hasAudio ?? true) && !$0.audioUrl.isEmpty }
        let taught = audible.filter { taughtIDs.contains($0.id) }.shuffled()
        let missedIDs = Set(QuizMissed.all.keys)
        let shaky = audible.filter { missedIDs.contains($0.id) && !taughtIDs.contains($0.id) }.shuffled()
        let rest = audible.filter { !taughtIDs.contains($0.id) && !missedIDs.contains($0.id) }.shuffled()
        let combined = Array((taught + shaky + rest).prefix(3))
        queue = combined.isEmpty ? Array(words.shuffled().prefix(3)) : combined
        introPlayTask?.cancel()
        if let first = queue.first {
            introPlayTask = Task {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
                playWord(first)
            }
        }
    }

    private func advance() {
        compare.reset()
        if index + 1 < queue.count {
            index += 1
            if let next = currentWord {
                playWord(next)
            }
        } else {
            finished = true
            xpPaid = SoloGameRewards.award(game: "suga_talk", xp: 5, maxPaidGames: 3)
            totalXP = UserDefaults.standard.integer(forKey: "ghar.xp.total")
            WinFanfare.play()
        }
    }

    private func resolvedAudioURL(for word: Word) -> URL? {
        guard word.hasAudio ?? true, !word.audioUrl.isEmpty else { return nil }
        let base = GharAPI.baseURLString.hasSuffix("/")
            ? String(GharAPI.baseURLString.dropLast())
            : GharAPI.baseURLString
        let path = word.audioUrl.hasPrefix("/") ? word.audioUrl : "/" + word.audioUrl
        guard let url = URL(string: base + path) else { return nil }
        if url.isFileURL, !FileManager.default.fileExists(atPath: url.path) { return nil }
        return url
    }

    private func playWord(_ word: Word) {
        sugaDriver.talk(duration: 1.4)
        if let url = resolvedAudioURL(for: word) {
            compare.playModel(url: url)
        } else {
            NepaliSpeaker.say(nepali: word.devanagari, romanized: word.romanized)
        }
    }

    private func beginRecording() async {
        permissionDenied = false
        if await compare.requestMic() {
            compare.startRecording()
        } else {
            permissionDenied = true
        }
    }
}
