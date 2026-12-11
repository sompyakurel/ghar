import SwiftUI
import AVFoundation

/// Record-and-compare pronunciation practice: the kid hears the model
/// (Som's cloned voice), records themself saying the word, then plays
/// both back side by side. No transcription, no grading — just listening
/// and shadowing. 100% on-device: nothing is uploaded anywhere.
///
/// Teaching notes:
/// - `AVAudioRecorder` writes straight to a temp file. The temp file is
///   deleted when the view disappears, so recordings never pile up.
/// - iOS shows the mic permission popup only from a user tap — that's why
///   permission is requested from the record button, not .onAppear.
/// - Mirrors MissionRecorder's session pattern (.playAndRecord +
///   .defaultToSpeaker so playback comes out the loudspeaker, not the
///   earpiece).
@MainActor
final class SpeakCompare: ObservableObject {
    @Published var isRecording = false
    @Published var elapsed: TimeInterval = 0
    @Published var hasRecording = false
    @Published var errorMessage: String?
    @Published var levels: [CGFloat] = Array(repeating: 0.15, count: 12)

    private var recorder: AVAudioRecorder?
    private var tickTimer: Timer?
    private var modelPlayer: AVPlayer?
    private var mePlayer: AVPlayer?
    private var comparePlayer: AVQueuePlayer?
    private var startingRecording = false
    private let stateLock = NSLock()
    private var cleanedUpFlag = false
    // Serial queue for audio-session work (same reason as MissionRecorder:
    // setActive can block the main thread).
    private let sessionQueue = DispatchQueue(label: "ghar.speakCompare", qos: .userInitiated)

    let fileURL: URL

    init(wordID: String) {
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("speakcheck_\(wordID).m4a")
    }

    deinit {
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func setCleanedUp(_ value: Bool) {
        stateLock.lock()
        cleanedUpFlag = value
        stateLock.unlock()
    }

    private func isCleanedUpSafe() -> Bool {
        stateLock.lock()
        let v = cleanedUpFlag
        stateLock.unlock()
        return v
    }

    /// iOS 17+: AVAudioApplication replaces the deprecated
    /// AVAudioSession.requestRecordPermission.
    func requestMic() async -> Bool {
        await withCheckedContinuation { cont in
            AVAudioApplication.requestRecordPermission { granted in
                cont.resume(returning: granted)
            }
        }
    }

    func startRecording() {
        guard !isRecording, !startingRecording else { return }
        startingRecording = true
        stopPlayers()
        errorMessage = nil
        setCleanedUp(false)
        let targetURL = fileURL
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.isCleanedUpSafe() {
                DispatchQueue.main.async { self.startingRecording = false }
                return
            }
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playAndRecord, mode: .default, options: .defaultToSpeaker)
            try? session.setActive(true)
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
            let recorder = try? AVAudioRecorder(url: targetURL, settings: settings)
            recorder?.isMeteringEnabled = true
            recorder?.record()
            let started = recorder?.isRecording ?? false
            if !started || self.isCleanedUpSafe() {
                recorder?.stop()
                try? FileManager.default.removeItem(at: targetURL)
                try? session.setCategory(.playback, mode: .default)
                try? session.setActive(true)
                DispatchQueue.main.async {
                    self.startingRecording = false
                    if !started && !self.isCleanedUpSafe() {
                        self.errorMessage = "Couldn't start the microphone. Try again!"
                    }
                }
                return
            }
            DispatchQueue.main.async {
                self.startingRecording = false
                guard !self.isCleanedUpSafe() else {
                    recorder?.stop()
                    try? FileManager.default.removeItem(at: targetURL)
                    self.restorePlaybackSession()
                    return
                }
                self.recorder = recorder
                self.isRecording = true
                self.hasRecording = false
                self.elapsed = 0
                self.levels = Array(repeating: 0.15, count: 12)
                self.startTick()
            }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        recorder?.stop()
        recorder = nil
        isRecording = false
        tickTimer?.invalidate()
        tickTimer = nil
        hasRecording = FileManager.default.fileExists(atPath: fileURL.path)
        restorePlaybackSession()
    }

    private func restorePlaybackSession() {
        sessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default)
            try? session.setActive(true)
        }
    }

    func playModel(url: URL) {
        stopPlayers()
        restorePlaybackSession()
        modelPlayer = AVPlayer(url: url)
        modelPlayer?.play()
    }

    func playMe() {
        guard hasRecording else { return }
        stopPlayers()
        restorePlaybackSession()
        mePlayer = AVPlayer(url: fileURL)
        mePlayer?.play()
    }

    func playCompare(modelURL: URL) {
        guard hasRecording else { return }
        stopPlayers()
        restorePlaybackSession()
        let items = [AVPlayerItem(url: modelURL), AVPlayerItem(url: fileURL)]
        comparePlayer = AVQueuePlayer(items: items)
        comparePlayer?.play()
    }

    /// "Try again": drop the take so the next recording starts fresh.
    func reset() {
        stopPlayers()
        hasRecording = false
        elapsed = 0
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// View is going away: stop everything and delete the temp file.
    func cleanup() {
        setCleanedUp(true)
        startingRecording = false
        tickTimer?.invalidate()
        tickTimer = nil
        recorder?.stop()
        recorder = nil
        isRecording = false
        hasRecording = false
        stopPlayers()
        let targetURL = fileURL
        try? FileManager.default.removeItem(at: targetURL)
        sessionQueue.async {
            try? FileManager.default.removeItem(at: targetURL)
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default)
            try? session.setActive(true)
        }
    }

    private func startTick() {
        tickTimer?.invalidate()
        // 10-second safety net + live audio level metering at ~12.5 Hz.
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRecording else { return }
                self.elapsed += 0.08
                if let rec = self.recorder {
                    rec.updateMeters()
                    let power = rec.averagePower(forChannel: 0) // -160...0 dB
                    let normalized = CGFloat(max(0.12, min(1.0, (power + 50) / 45)))
                    self.levels.removeFirst()
                    self.levels.append(normalized)
                }
                if self.elapsed >= 10 { self.stopRecording() }
            }
        }
    }

    private func stopPlayers() {
        modelPlayer?.pause()
        modelPlayer = nil
        mePlayer?.pause()
        mePlayer = nil
        comparePlayer?.pause()
        comparePlayer = nil
    }
}

/// The record-and-compare screen for one word. Takes a Word so any word
/// row in the app can present it with one line: SpeakCheckView(word: word).
struct SpeakCheckView: View {
    let word: Word
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var compare: SpeakCompare
    @State private var permissionDenied = false
    @State private var showingSettingsGate = false

    init(word: Word) {
        self.word = word
        _compare = StateObject(wrappedValue: SpeakCompare(wordID: word.id))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                // The word to practice.
                VStack(spacing: 6) {
                    Text("Listen, say it, then compare!")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(word.devanagari)
                        .font(.system(size: 64))
                    Text("\(word.romanized) — \(word.english)")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top)

                if permissionDenied {
                    VStack(spacing: 8) {
                        Text("Microphone is off — turn it on in Settings to practice speaking.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                        Button("Open Settings") {
                            showingSettingsGate = true
                        }
                        .font(.subheadline)
                        .buttonStyle(.bordered)
                    }
                }

                // Step 1: hear the model.
                Button {
                    playModel()
                } label: {
                    Label("1 · Hear it", systemImage: "speaker.wave.2.fill")
                        .font(.title3)
                        .padding(.horizontal)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                // Same dimming pattern as WordRow's speaker button: no
                // recording yet → dimmed instead of silently doing nothing.
                .disabled(!(word.hasAudio ?? true))
                .opacity((word.hasAudio ?? true) ? 1 : 0.4)

                // Step 2: record yourself.
                if compare.isRecording {
                    VStack(spacing: 12) {
                        HStack(alignment: .center, spacing: 5) {
                            ForEach(Array(compare.levels.enumerated()), id: \.offset) { _, level in
                                Capsule()
                                    .fill(Color.red.gradient)
                                    .frame(width: 6, height: max(8, level * 42))
                                    .animation(.easeOut(duration: 0.08), value: level)
                            }
                        }
                        .frame(height: 44)
                        Text("● Recording… \(Int(compare.elapsed))s")
                            .font(.headline)
                            .foregroundStyle(.red)
                        Button("Stop") { compare.stopRecording() }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .controlSize(.large)
                    }
                } else if !compare.hasRecording {
                    Button {
                        Task { await beginRecording() }
                    } label: {
                        Label("2 · Say it", systemImage: "mic.fill")
                            .font(.title2)
                            .padding(.horizontal)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }

                // Step 3: compare the two.
                if compare.hasRecording && !compare.isRecording {
                    VStack(spacing: 12) {
                        Text("3 · Compare — how close were you?")
                            .font(.headline)
                        if word.hasAudio ?? true {
                            Button {
                                if let url = URL(string: GharAPI.baseURLString + word.audioUrl) {
                                    compare.playCompare(modelURL: url)
                                }
                            } label: {
                                Label("Compare: Model → Me", systemImage: "waveform")
                                    .font(.headline)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        HStack(spacing: 16) {
                            Button {
                                playModel()
                            } label: {
                                Label("Hear model", systemImage: "speaker.wave.2.fill")
                            }
                            .buttonStyle(.bordered)
                            .disabled(!(word.hasAudio ?? true))
                            Button {
                                compare.playMe()
                            } label: {
                                Label("Hear me", systemImage: "play.fill")
                            }
                            .buttonStyle(.bordered)
                        }
                        Button("Try again") { compare.reset() }
                            .font(.subheadline)
                    }
                }

                if let err = compare.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Spacer()
                Text("Your voice stays on this phone — nothing is uploaded.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            .padding()
            .navigationTitle("Say it")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onDisappear { compare.cleanup() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { compare.cleanup() }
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

    private func playModel() {
        guard let url = URL(string: GharAPI.baseURLString + word.audioUrl) else { return }
        compare.playModel(url: url)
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
