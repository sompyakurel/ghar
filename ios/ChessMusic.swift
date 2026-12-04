import AVFoundation
import SwiftUI

/// Chess music + sound effects, copied from the website's chess.html:
/// a gentle pentatonic loop (E G A G E D C D | E G C5 A G E D rest),
/// eighth notes at 76 BPM, triangle-wave melody over a soft bass and
/// a low C drone — all synthesized in-app, no audio files, no
/// copyright. The loop is rendered to a temp WAV and played with
/// AVAudioPlayer on repeat, the same proven path as BaghChalMusic
/// (an AVAudioEngine + player-node version never produced sound on
/// the device, so this renders offline instead).
///
/// Toggles match the web's: Music on/off (ghar.chess.music) and
/// Sounds on/off (ghar.chess.sounds), both default on, persisted in
/// UserDefaults under the web's keys.
final class ChessMusic: ObservableObject {
    @Published var statusLine = ""

    private var loopPlayer: AVAudioPlayer?
    private var sfxPlayer: AVAudioPlayer?
    private var tempFiles: [URL] = []
    private var genToken = 0
    private let sr = 44100.0

    /// The web's melody, in Hz (0 = rest). 16 eighth notes at 76 BPM.
    private let melody: [Double] = [329.63, 392.00, 440.00, 392.00,
                                     329.63, 293.66, 261.63, 293.66,
                                     329.63, 392.00, 523.25, 440.00,
                                     392.00, 329.63, 293.66, 0]
    /// One eighth note at 76 BPM, ~0.395 s.
    private let stepDur = 60.0 / 76.0 / 2.0

    @Published var musicOn: Bool {
        didSet { UserDefaults.standard.set(musicOn, forKey: "ghar.chess.music") }
    }
    @Published var sfxOn: Bool {
        didSet { UserDefaults.standard.set(sfxOn, forKey: "ghar.chess.sounds") }
    }

    init() {
        musicOn = UserDefaults.standard.object(forKey: "ghar.chess.music") as? Bool ?? true
        sfxOn = UserDefaults.standard.object(forKey: "ghar.chess.sounds") as? Bool ?? true
    }

    /// Starts the background loop (no-op when Music is off, or when
    /// the loop is already playing — scenePhase can fire active
    /// twice, and restarting would hiccup the melody).
    func start() {
        guard musicOn else { return }
        guard loopPlayer?.isPlaying != true else { return }
        genToken += 1
        let token = genToken
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let samples = self.composeLoop()
            guard let url = self.writeWAV(samples, name: "chess-loop") else {
                DispatchQueue.main.async {
                    if self.genToken == token { self.statusLine = "music: couldn't write temp file" }
                }
                return
            }
            // Create and start the player off the main thread:
            // play() activates the audio session synchronously, which
            // Xcode flags if it happens on the main thread.
            do {
                let p = try AVAudioPlayer(contentsOf: url)
                p.numberOfLoops = -1
                // Music sits under the move sounds (Som, 2026-12-03:
                // "the music can be tuned down a bit").
                p.volume = 0.5
                p.prepareToPlay()
                guard p.play() else {
                    DispatchQueue.main.async {
                        if self.genToken == token {
                            self.statusLine = "music: play() refused — session \(AVAudioSession.sharedInstance().category.rawValue)"
                        }
                    }
                    return
                }
                DispatchQueue.main.async {
                    self.tempFiles.append(url)
                    guard self.genToken == token else { p.stop(); return }
                    let old = self.loopPlayer
                    self.loopPlayer = p
                    old?.stop()
                    self.statusLine = ""
                }
            } catch {
                DispatchQueue.main.async {
                    if self.genToken == token { self.statusLine = "music failed: \(error.localizedDescription)" }
                }
            }
        }
    }

    func stop() {
        genToken += 1
        loopPlayer?.stop(); loopPlayer = nil
        sfxPlayer?.stop(); sfxPlayer = nil
        for url in tempFiles { try? FileManager.default.removeItem(at: url) }
        tempFiles = []
    }

    // MARK: - Sound effects (the web's sfxMove / sfxCapture / sfxCheck / sfxEnd)

    /// A thock (the web's sfxMove: 150 Hz sine + 240 Hz triangle).
    /// Louder than the web's — the move sound is the one you hear
    /// on every turn, so it sits above the music (Som, 2026-12-03:
    /// "the sound turned up on moves").
    func sfxMove() {
        playSFX([(150, 0, 0.09, .sine, 1.0), (240, 0, 0.06, .triangle, 0.5)], length: 0.15)
    }

    /// A lower thock (the web's sfxCapture: 120 Hz + 180 Hz).
    func sfxCapture() {
        playSFX([(120, 0, 0.12, .sine, 1.0), (180, 0.03, 0.10, .triangle, 0.5)], length: 0.2)
    }

    /// Two bright notes (the web's sfxCheck: E5 then C5).
    func sfxCheck() {
        playSFX([(659.25, 0, 0.18, .triangle, 0.5), (523.25, 0.14, 0.22, .triangle, 0.5)], length: 0.4)
    }

    /// Win: a rising four-note arpeggio. Lose: three falling notes.
    /// Draw (nil): two even notes. The web's sfxEnd.
    func sfxEnd(win: Bool?) {
        if win == true {
            playSFX([(523.25, 0, 0.3, .triangle, 0.5), (659.25, 0.13, 0.3, .triangle, 0.5),
                     (783.99, 0.26, 0.3, .triangle, 0.5), (1046.5, 0.39, 0.3, .triangle, 0.5)], length: 0.8)
        } else if win == false {
            playSFX([(392.00, 0, 0.3, .triangle, 0.45), (329.63, 0.16, 0.3, .triangle, 0.45),
                     (261.63, 0.32, 0.3, .triangle, 0.45)], length: 0.7)
        } else {
            playSFX([(440, 0, 0.25, .triangle, 0.45), (440, 0.22, 0.25, .triangle, 0.45)], length: 0.55)
        }
    }

    private func playSFX(_ notes: [(freq: Double, at: Double, dur: Double, type: Wave, amp: Double)], length: Double) {
        guard sfxOn else { return }
        genToken += 1
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var samples = [Float](repeating: 0, count: Int(self.sr * length) + Int(self.sr * 0.05))
            for n in notes {
                self.addTone(into: &samples, freq: n.freq, at: n.at, dur: n.dur, type: n.type, amp: n.amp)
            }
            guard let url = self.writeWAV(samples, name: "chess-sfx") else { return }
            do {
                let p = try AVAudioPlayer(contentsOf: url)
                // Full volume — the move thock should sit clearly
                // above the (now quieter) music.
                p.volume = 1.0
                p.play()
                DispatchQueue.main.async {
                    self.tempFiles.append(url)
                    self.sfxPlayer?.stop()
                    self.sfxPlayer = p
                }
            } catch {
                // A missed blip is not worth surfacing; the loop's
                // statusLine already covers real failures.
            }
        }
    }

    // MARK: - Rendering

    private enum Wave { case sine, triangle }

    /// One seamless loop: the 16-step melody, a bass note every four
    /// steps (C3 on steps 0 and 8, G2 elsewhere), and a low C drone.
    private func composeLoop() -> [Float] {
        let loopDur = Double(melody.count) * stepDur
        var samples = [Float](repeating: 0, count: Int(sr * loopDur))
        for (i, f) in melody.enumerated() where f > 0 {
            addTone(into: &samples, freq: f, at: Double(i) * stepDur,
                    dur: stepDur * 1.8, type: .triangle, amp: 0.5)
        }
        for i in stride(from: 0, to: melody.count, by: 4) {
            let bf = (i == 0 || i == 8) ? 130.81 : 98.00
            addTone(into: &samples, freq: bf, at: Double(i) * stepDur,
                    dur: stepDur * 3.2, type: .sine, amp: 0.4)
        }
        addDrone(into: &samples, freq: 65.41, amp: 0.05)
        // Normalize: the loop uses the full dynamic range.
        var peak: Float = 0.0001
        for s in samples { let a = abs(s); if a > peak { peak = a } }
        let g = Float(0.89) / peak
        for i in 0..<samples.count { samples[i] *= g }
        // Tiny fades at the seam so the loop restarts without a click.
        let fade = Int(sr * 0.05)
        if samples.count > fade * 2 {
            for i in 0..<fade {
                let w = Float(Double(i) / Double(fade))
                samples[i] *= w
                samples[samples.count - 1 - i] *= w
            }
        }
        return samples
    }

    /// A tone with the web's envelope: a quick 20 ms attack, then an
    /// exponential decay to ~0.001 by the end of its duration.
    private func addTone(into samples: inout [Float], freq: Double, at startTime: Double,
                         dur: Double, type: Wave, amp: Double) {
        let start = Int(startTime * sr)
        guard start < samples.count else { return }
        let frames = Int(dur * sr)
        for i in 0..<frames {
            let idx = start + i
            if idx >= samples.count { break }
            let t = Double(i) / sr
            let attack = min(1.0, t / 0.02)
            let decay = exp(-t * 6.9 / dur)
            let env = attack * decay
            let phase = freq * t
            let v: Double
            switch type {
            case .sine:
                v = sin(2 * .pi * phase)
            case .triangle:
                let p = phase.truncatingRemainder(dividingBy: 1.0)
                v = 2.0 * abs(2.0 * p - 1.0) - 1.0
            }
            samples[idx] += Float(v * env * amp)
        }
    }

    /// A continuous low tone under everything (the web's 65.41 Hz drone).
    private func addDrone(into samples: inout [Float], freq: Double, amp: Double) {
        for i in 0..<samples.count {
            let t = Double(i) / sr
            samples[i] += Float(sin(2 * .pi * freq * t) * amp)
        }
    }

    /// Writes mono 16-bit PCM WAV to a temp file (same writer as BaghChalMusic).
    private func writeWAV(_ samples: [Float], name: String) -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString).wav")
        var data = Data()
        data.reserveCapacity(44 + samples.count * 2)
        func appendU32(_ v: UInt32) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendU32(UInt32(36 + samples.count * 2))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendU32(16)
        appendU16(1)                       // PCM
        appendU16(1)                       // mono
        appendU32(UInt32(sr))
        appendU32(UInt32(sr) * 2)          // byte rate
        appendU16(2)                       // block align
        appendU16(16)                      // bits per sample
        data.append(contentsOf: "data".utf8)
        appendU32(UInt32(samples.count * 2))
        for s in samples {
            let v = Int16(max(-1, min(1, s)) * 32767)
            appendU16(UInt16(bitPattern: v))
        }
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
