import SwiftUI
import AVFoundation

// MARK: - Sentences — an exact copy of the website's Sentences page
//
// The website (ghar-web/sentences.html) is ONE page with two tabs:
//   🗣️ Phrases — Everyday Phrases, 5 groups, 25 phrases.
//   🎮 Build-a-Sentence — one run: 3 words per pattern, shuffled,
//      12 questions, patterns mixed. Not four separate lessons.
// This view copies that page exactly. Simple, like the site.
//
// The game (Build-a-Sentence):
// - 4 patterns, word pools verbatim from the website's PATTERNS.
// - A run samples 3 words per pattern, shuffled = 12 questions,
//   then the question order is shuffled so patterns are mixed.
// - Each question: the picture word + 2 distractors from the SAME
//   pattern's pool, shuffled = 3 options.
// - Pattern 1 (यो ___ हो।) plays "यो के हो?" (What is this?) when
//   the question is dealt. Patterns 2–4 play no question clip —
//   exactly like the website (only pattern 1 sets clip: true).
// - +5 XP clean, +2 after a miss. Correct plays the word's clip;
//   wrong plays a random "भएन" (vayena) clip.
// - Done screen: +earnedXP · correct/12, then "Play again" builds
//   a fresh run.
//
// Audio note: the yo-ke-ho + vayena clips live on the WEBSITE
// (gharlearn.com/assets/audio/...) — the backend does not have
// them (404). The app streams those three clips from the website
// URL. The word clips come from the backend, as everywhere else.
//
// Phrases: tap to hear. If a phrase has a recorded clip, play
// that; if not, read it with the phone's Nepali voice (TTS).
// None are recorded yet, so they all use TTS for now (Som,
// 2026-12-03). The website's phrases are text-only — the app
// adds the voice, which is the point of having them in the app.
struct SentencesView: View {
    let words: [Word]

    @AppStorage("ghar.xp.total") private var totalXP = 0
    // Lands on Build-a-Sentence, like the website: the site builds a
    // run and deals the first question on load, so the game is what
    // you see when you open Sentences (Som, 2026-12-03).
    @State private var mode: SentencesMode = .game
    @State private var started = false
    @State private var questions: [SentenceRunQuestion] = []
    @State private var order: [Int] = []
    @State private var index = 0
    @State private var options: [Word] = []
    @State private var picked: Word? = nil
    @State private var correctCount = 0
    @State private var earnedXP = 0
    @State private var wrongPicks = Set<String>()
    @State private var finished = false
    @State private var player: AVPlayer?

    private var byID: [String: Word] {
        Dictionary(words.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var current: SentenceRunQuestion { questions[order[index]] }

    var body: some View {
        VStack(spacing: 0) {
            // The two tabs, like the website's .sent-tabs.
            HStack(spacing: 8) {
                tabButton(title: "🗣️ Phrases", mode: .phrases)
                tabButton(title: "🎮 Build-a-Sentence", mode: .game)
            }
            .padding(.top, 10)
            .padding(.horizontal)

            if mode == .phrases {
                phrasesTab
            } else if finished {
                doneView
            } else if started && !questions.isEmpty {
                gameTab
            } else {
                // The run is built in onAppear (startGameIfNeeded).
                // The first body evaluation happens BEFORE onAppear,
                // so questions/order are still empty here — touching
                // `current` now crashes (index out of range). Show a
                // spinner until the run exists; onAppear starts the
                // game immediately, so this lasts one frame.
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Sentences")
        .navigationBarTitleDisplayMode(.inline)
        .background(Color(.systemGroupedBackground))
        .onAppear { startGameIfNeeded() }
    }

    /// Builds a run and deals the first question, once — the
    /// website does this on load, so Sentences opens on the game.
    private func startGameIfNeeded() {
        guard !started else { return }
        started = true
        questions = buildRun()
        order = questions.indices.shuffled()
        dealQuestion()
    }

    private func tabButton(title: String, mode: SentencesMode) -> some View {
        Button {
            self.mode = mode
            if mode == .game { startGameIfNeeded() }
        } label: {
            Text(title)
                .font(.subheadline).bold()
                .padding(.vertical, 9)
                .padding(.horizontal, 18)
                .background(self.mode == mode ? Color.green : Color(.systemBackground))
                .foregroundStyle(self.mode == mode ? .white : Color(.secondaryLabel))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.green.opacity(0.3), lineWidth: self.mode == mode ? 0 : 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Phrases tab

    private var phrasesTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(spacing: 6) {
                    Text("🗣️ Everyday Phrases")
                        .font(.title2).bold()
                    Text("Real sentences to say to your family — read them out loud together.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                ForEach(PhraseData.groups) { group in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(group.title)
                            .font(.title3).bold()
                            .padding(.horizontal)
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                            ForEach(group.phrases) { phrase in
                                PhraseCard(phrase: phrase)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            }
            .padding(.vertical)
        }
    }

    // MARK: - Build-a-Sentence tab

    private var gameTab: some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack {
                    Text("📝 Build a Sentence")
                        .font(.headline)
                    Spacer()
                    Text("⭐ \(totalXP) XP · \(index + 1) / \(questions.count)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)
                .padding(.top, 10)

                Text(current.pattern.hintEn)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)

                ProgressView(value: Double(index), total: Double(questions.count))
                    .padding(.horizontal)

                sentencePicture(current.pictureWord)
                    .frame(width: 152, height: 152)
                    .clipShape(RoundedRectangle(cornerRadius: 22))
                    .shadow(radius: 5)
                    .padding(.top, 4)

                HStack(spacing: 6) {
                    Text(current.pattern.prefix)
                    if let picked {
                        Text(picked.devanagari)
                            .bold()
                            .foregroundStyle(.green)
                            .transition(.scale)
                    } else {
                        Text("___")
                            .foregroundStyle(.secondary)
                    }
                    Text(current.pattern.suffix)
                }
                .font(.system(size: 34, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.55)
                .padding(.horizontal)

                VStack(spacing: 2) {
                    if picked == nil {
                        Text("Tap the missing word")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text(wrongPicks.isEmpty ? "⭐ +5 XP" : "😅 +2 XP now")
                        .font(.headline)
                        .foregroundStyle(wrongPicks.isEmpty ? .green : .orange)
                }

                VStack(spacing: 10) {
                    ForEach(options, id: \.id) { word in
                        choiceButton(word)
                    }
                }
                .padding(.horizontal)

                HStack(spacing: 12) {
                    if picked != nil {
                        Button("Next →") { nextQuestion() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    } else {
                        Button {
                            skipQuestion()
                        } label: {
                            Text("Skip →")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.bordered)
                        .tint(.secondary)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 20)
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func sentencePicture(_ word: Word) -> some View {
        if let imagePath = word.image,
           let url = URL(string: GharAPI.baseURLString + imagePath) {
            AsyncImage(url: url) { phase in
                if case .success(let image) = phase {
                    image.resizable().scaledToFill()
                } else {
                    Color.gray.opacity(0.15)
                        .overlay(Text(word.devanagari).font(.largeTitle))
                }
            }
        } else {
            Color.gray.opacity(0.15)
                .overlay(Text(word.devanagari).font(.largeTitle))
        }
    }

    private func choiceButton(_ word: Word) -> some View {
        let isWrong = wrongPicks.contains(word.id)
        return Button {
            pick(word)
        } label: {
            VStack(spacing: 2) {
                Text(word.devanagari)
                    .font(.title2).bold()
                Text(word.romanized)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .padding(.horizontal, 14)
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(isWrong ? .red.opacity(0.6) : .clear, lineWidth: 2)
            )
            .shadow(color: .black.opacity(0.05), radius: 3, x: 0, y: 2)
        }
        .buttonStyle(.plain)
        .disabled(picked != nil || isWrong)
        .opacity(isWrong ? 0.5 : 1)
        .rotationEffect(.degrees(isWrong ? 2 : 0))
    }

    private var doneView: some View {
        VStack(spacing: 20) {
            Spacer()
            Text("🎉").font(.system(size: 72))
            Text("You built sentences!")
                .font(.title).bold()
            Text("+\(earnedXP) XP · \(correctCount)/\(questions.count) correct")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("This is a ___, I like ___, I see a ___, this is my ___ — real Nepali sentences!")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Button("Play again") {
                index = 0
                correctCount = 0
                earnedXP = 0
                finished = false
                questions = buildRun()
                order = questions.indices.shuffled()
                dealQuestion()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Spacer()
        }
        .padding()
    }

    // MARK: - Game logic (the website's buildRun / dealQuestion / pick)

    /// One run: 3 words per pattern, shuffled = 12 questions.
    private func buildRun() -> [SentenceRunQuestion] {
        var run: [SentenceRunQuestion] = []
        for pat in SentencePattern.all {
            let pool = pat.ids.compactMap { byID[$0] }
            for w in Array(pool.shuffled().prefix(3)) {
                run.append(SentenceRunQuestion(pictureWord: w, pattern: pat))
            }
        }
        return run
    }

    private func dealQuestion() {
        picked = nil
        wrongPicks = []
        guard !questions.isEmpty, order.indices.contains(index) else { return }
        let q = current
        let pool = q.pattern.ids.compactMap { byID[$0] }.filter { $0.id != q.pictureWord.id }
        let distractors = Array(pool.shuffled().prefix(2))
        options = ([q.pictureWord] + distractors).shuffled()
        // Ask "यो के हो?" (What is this?) — only pattern 1 sets
        // clip: true, exactly like the website.
        if q.pattern.clip { playYoKeHo() }
    }

    private func pick(_ word: Word) {
        guard picked == nil else { return }
        if word.id == current.pictureWord.id {
            let wasClean = wrongPicks.isEmpty
            picked = word
            correctCount += 1
            let earned = wasClean ? 5 : 2
            totalXP += earned
            earnedXP += earned
            QuizStats.recordCorrect()
            if wasClean { QuizMissed.noteMastered(current.pictureWord.id) }
            CorrectDing.play()
            playWordClip(current.pictureWord)
        } else {
            if wrongPicks.isEmpty { QuizMissed.noteMiss(current.pictureWord.id) }
            wrongPicks.insert(word.id)
            QuizStats.recordWrong()
            WrongAnswerFeedback.play()
        }
    }

    private func skipQuestion() {
        player?.pause()
        nextQuestion()
    }

    private func nextQuestion() {
        if index + 1 < questions.count {
            index += 1
            dealQuestion()
        } else {
            finished = true
        }
    }

    // MARK: - Audio

    /// "यो के हो?" — the website's question clip, played when a
    /// pattern-1 question is dealt. Streams from the website (the
    /// backend does not have this clip).
    private func playYoKeHo() {
        playClip(urlString: "https://gharlearn.com/assets/audio/bhunte/sent_yo_ke_ho_np.m4a")
    }

    /// A random "भएन" clip on a wrong pick, like the website.
    /// Streams from the website (the backend does not have them).
    private func playWrongFeedback() {
        let clips = [
            "https://gharlearn.com/assets/audio/nepal-v1/feedback_vayena_1_np.m4a",
            "https://gharlearn.com/assets/audio/nepal-v1/feedback_vayena_2_np.m4a",
        ]
        if let url = clips.randomElement() { playClip(urlString: url) }
    }

    private func playClip(urlString: String) {
        guard let url = URL(string: urlString) else { return }
        player?.pause()
        player = AVPlayer(url: url)
        player?.play()
    }

    /// Plays the answer word's cloned clip. No TTS — the kid hears the
    /// real voice saying the word they just matched to the picture.
    private func playWordClip(_ word: Word) {
        if word.hasAudio == true, let url = URL(string: GharAPI.baseURLString + word.audioUrl) {
            player?.pause()
            player = AVPlayer(url: url)
            player?.play()
        } else {
            let nepali = "\(current.pattern.prefix) \(word.devanagari) \(current.pattern.suffix)"
            let romanized = "\(current.pattern.prefixRomanized) \(word.romanized) \(current.pattern.suffixRomanized)"
            NepaliSpeaker.say(nepali: nepali, romanized: romanized)
        }
    }
}

enum SentencesMode {
    case phrases, game
}

// MARK: - Content (the website's PATTERNS, verbatim)

/// One fill-in-the-blank sentence question: a picture word + the
/// pattern it completes.
struct SentenceRunQuestion {
    let pictureWord: Word
    let pattern: SentencePattern
}

/// A sentence pattern: prefix + suffix + the word pool it draws from.
/// `clip` is true only for pattern 1 (यो ___ हो।) — the spoken
/// question clip exists only for it, so only it plays "यो के हो?".
struct SentencePattern {
    let prefix: String
    let prefixRomanized: String
    let suffix: String
    let suffixRomanized: String
    let hintEn: String
    let clip: Bool
    let ids: [String]

    static let all: [SentencePattern] = [
        SentencePattern(prefix: "यो", prefixRomanized: "yo",
                        suffix: "हो।", suffixRomanized: "ho.",
                        hintEn: "This is a ___", clip: true,
                        ids: ["kitab", "kukur", "biralo", "chara", "syau", "kera", "haatti", "baandar", "ghoda", "bagh", "maachha", "kharayo", "suntala", "bhuinkatahar", "gaai", "bakhra"]),
        SentencePattern(prefix: "मलाई", prefixRomanized: "malai",
                        suffix: "मन पर्छ।", suffixRomanized: "man parchha.",
                        hintEn: "I like ___", clip: false,
                        ids: ["syau", "kera", "suntala", "bhuinkatahar", "kagati", "kukur", "biralo", "chara", "maachha"]),
        SentencePattern(prefix: "म", prefixRomanized: "ma",
                        suffix: "देख्छु।", suffixRomanized: "dekhchhu.",
                        hintEn: "I see a ___", clip: false,
                        ids: ["haatti", "baandar", "ghoda", "bagh", "gaai", "bakhra", "kharayo", "kukur", "biralo", "chara"]),
        SentencePattern(prefix: "यो मेरो", prefixRomanized: "yo mero",
                        suffix: "हो।", suffixRomanized: "ho.",
                        hintEn: "This is my ___", clip: false,
                        ids: ["haat", "khutta", "mukh", "naak", "kaan", "aankha", "tauko", "pet", "dhaad", "aunla", "daant", "kapaal"]),
    ]
}

// MARK: - Phrases (the website's PHRASES, verbatim — tap to hear, TTS)

/// One phrase card: Devanagari big, romanization under it, English
/// under that. Tap to hear it. The rule (Som, 2026-12-03): if a
/// phrase has a recorded clip, play that; if not, read it with the
/// phone's Nepali voice (TTS). No phrase has a recording yet, so
/// they all use TTS for now — set recordedAudioURL when one is
/// recorded and it will play instead.
private struct PhraseCard: View {
    let phrase: Phrase
    @State private var player: AVPlayer?

    var body: some View {
        Button {
            if let audioURL = phrase.recordedAudioURL,
               let url = URL(string: audioURL) {
                player?.pause()
                player = AVPlayer(url: url)
                player?.play()
            } else {
                NepaliSpeaker.say(nepali: phrase.deva, romanized: phrase.rom)
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(phrase.deva)
                    .font(.title3)
                    .bold()
                    .lineLimit(2)
                Text(phrase.rom)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(phrase.en)
                    .font(.subheadline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.06), radius: 3, x: 0, y: 2)
        }
        .buttonStyle(.plain)
    }
}

struct Phrase: Identifiable {
    let id: String
    let deva: String
    let rom: String
    let en: String
    /// A recorded clip for this phrase, if one exists. Nil for all
    /// 25 phrases right now — none are recorded, so they use TTS.
    /// Set this to a clip URL when a phrase is recorded and the
    /// card will play the recording instead of TTS.
    var recordedAudioURL: String? = nil
}

struct PhraseGroup: Identifiable {
    let id: String
    let title: String
    let phrases: [Phrase]
}

enum PhraseData {
    static let groups: [PhraseGroup] = [
        PhraseGroup(id: "greeting", title: "👋 Meeting & greeting", phrases: [
            Phrase(id: "namaste", deva: "नमस्ते", rom: "Namaste", en: "Hello"),
            Phrase(id: "shubha-prabhat", deva: "शुभ प्रभात", rom: "Shubha prabhat", en: "Good morning"),
            Phrase(id: "shubha-ratri", deva: "शुभ रात्रि", rom: "Shubha ratri", en: "Good night"),
            Phrase(id: "tapai-kasto", deva: "तपाईंलाई कस्तो छ?", rom: "Tapailai kasto chha?", en: "How are you?"),
            Phrase(id: "malai-thik", deva: "मलाई ठिक छ", rom: "Malai thik chha", en: "I am fine"),
            Phrase(id: "pheri-bhetaula", deva: "फेरि भेटौंला", rom: "Pheri bhetaula", en: "See you again"),
        ]),
        PhraseGroup(id: "about-me", title: "🙋 About me", phrases: [
            Phrase(id: "mero-naam", deva: "मेरो नाम ___ हो", rom: "Mero naam ___ ho", en: "My name is ___"),
            Phrase(id: "america-baschhu", deva: "म अमेरिकामा बस्छु", rom: "Ma America-ma baschhu", en: "I live in America"),
            Phrase(id: "nepali-sikdai", deva: "म नेपाली सिक्दै छु", rom: "Ma Nepali sikdai chhu", en: "I am learning Nepali"),
            Phrase(id: "nepali-man-parchha", deva: "मलाई नेपाली मन पर्छ", rom: "Malai Nepali man parchha", en: "I like Nepali"),
        ]),
        PhraseGroup(id: "at-home", title: "🏠 At home", phrases: [
            Phrase(id: "bhok-lagyo", deva: "मलाई भोक लाग्यो", rom: "Malai bhok lagyo", en: "I am hungry"),
            Phrase(id: "tirkha-lagyo", deva: "मलाई तिर्खा लाग्यो", rom: "Malai tirkha lagyo", en: "I am thirsty"),
            Phrase(id: "pani-chahiyo", deva: "मलाई पानी चाहियो", rom: "Malai pani chahiyo", en: "I need water"),
            Phrase(id: "bhat-khana", deva: "मलाई भात खान मन छ", rom: "Malai bhat khana man chha", en: "I want to eat rice"),
            Phrase(id: "sutna-janchhu", deva: "म सुत्न जान्छु", rom: "Ma sutna janchhu", en: "I am going to sleep"),
            Phrase(id: "ek-chhin", deva: "एक छिन पर्खनुहोस्", rom: "Ek chhin parkhanuhos", en: "Please wait a moment"),
        ]),
        PhraseGroup(id: "polite", title: "💛 Polite words", phrases: [
            Phrase(id: "dhanyabad", deva: "धन्यवाद", rom: "Dhanyabad", en: "Thank you"),
            Phrase(id: "hajuraama-dhanyabad", deva: "हजुरआमालाई धन्यवाद", rom: "Hajuraamalai dhanyabad", en: "Thank you, grandmother"),
            Phrase(id: "kripaya", deva: "कृपया", rom: "Kripaya", en: "Please"),
            Phrase(id: "maaf-garnuhos", deva: "माफ गर्नुहोस्", rom: "Maaf garnuhos", en: "Excuse me / sorry"),
            Phrase(id: "hunchha", deva: "हुन्छ", rom: "Hunchha", en: "Okay"),
        ]),
        PhraseGroup(id: "feelings", title: "😊 Feelings", phrases: [
            Phrase(id: "khushi-chhu", deva: "म खुशी छु", rom: "Ma khushi chhu", en: "I am happy"),
            Phrase(id: "dukha-lagyo", deva: "मलाई दुःख लाग्यो", rom: "Malai dukha lagyo", en: "I am sad"),
            Phrase(id: "tapai-man-parchha", deva: "मलाई तपाईं मन पर्छ", rom: "Malai tapai man parchha", en: "I like you"),
            Phrase(id: "maya-garchhu", deva: "म तपाईंलाई माया गर्छु", rom: "Ma tapailai maya garchhu", en: "I love you"),
        ]),
    ]
}

// MARK: - Quiz tab entry card (one card — the whole Sentences page)
//
// Drop this into QuizMenuView under Intermediate:
//   NavigationLink { if isUnlocked { SentencesView(words: pack.decks.flatMap { $0.words }) } else { PaywallView() } } label: { SentencesEntryCard() }
struct SentencesEntryCard: View {
    var body: some View {
        HStack(spacing: 12) {
            Text("📝")
                .font(.largeTitle)
                .frame(width: 58, height: 58)
                .background(Color.purple.opacity(0.15))
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text("Sentences")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text("Build a sentence · Everyday phrases")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .foregroundStyle(.tertiary)
        }
        .padding()
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.06), radius: 4, x: 0, y: 2)
    }
}

/// Synthesized "ding" for correct answers. No audio file needed, and it
/// plays even with the silent switch on (uses the playback audio session).
private enum CorrectDing {
    private static var engine: AVAudioEngine?
    private static let queue = DispatchQueue(label: "ghar.correctding", qos: .userInitiated)

    static func play() {
        queue.async {
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                try AVAudioSession.sharedInstance().setActive(true)
            } catch { /* still try to play */ }
            Self.playEngineSound()
        }
    }

    private static func playEngineSound() {
        let engine = AVAudioEngine()
        self.engine?.stop()
        self.engine = engine

        let sampleRate = 44_100.0
        let duration = 0.6
        let freq = 880.0

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return }
        let frameCount = AVAudioFrameCount(sampleRate * duration)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
        buffer.frameLength = frameCount

        let data = buffer.floatChannelData![0]
        for i in 0 ..< Int(frameCount) {
            let t = Double(i) / sampleRate
            let envelope = exp(-t * 6.0)
            let tone = sin(2 * .pi * freq * t) * 0.6
                     + sin(2 * .pi * freq * 2 * t) * 0.2
            data[i] = Float(tone * envelope * 0.5)
        }

        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch { return }
        player.scheduleBuffer(buffer) {
            queue.asyncAfter(deadline: .now() + 0.1) {
                engine.stop()
                if CorrectDing.engine === engine { CorrectDing.engine = nil }
            }
        }
        player.play()
    }
}