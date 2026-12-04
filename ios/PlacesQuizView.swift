import SwiftUI
import AVFoundation

/// Places Quiz (Phase 5.6): the solo map quiz, ported from the website's
/// places-quiz.html. "Where is this place?" over the same 27 places as
/// Danfe's map, with the same rules:
///   * Free = exactly 4 questions (Kathmandu + Pokhara + a mountain
///     taste). Premium = a 15-question run over all 27 places.
///   * +5 XP for a clean answer, +2 after a miss. The score counts
///     CLEAN answers only. Best score kept per tier.
///   * Question types: tap the province on the map, listen then tap,
///     which province is this place in, which place is in this
///     province, province capitals (both directions), and which
///     mountain is taller.
///   * A first miss shows a province hint — a nudge that never states
///     the answer. The fact shows after the solve, as the learning
///     moment.
/// Places Quiz answers count on the Quiz board like any quiz
/// (QuizStats), but a missed place is NOT a vocabulary miss — it does
/// not go into Shaky Words.

// MARK: - Question model

enum PQQuestion {
    case tap(place: MapPlace)
    case listen(place: MapPlace)
    // MCQ questions carry their options + the correct label, built ONCE
    // in the run builder. The view only displays them — it never
    // re-shuffles, so the buttons the kid sees are always the ones the
    // answer check was built against.
    case mcqProvince(place: MapPlace, options: [String], correct: String)
    case mcqPlace(province: MapProvince, place: MapPlace, options: [String], correct: String)
    case capital(form: CapitalForm, province: MapProvince, options: [String], correct: String)
    case peaks(a: MapPeak, b: MapPeak)

    enum CapitalForm { case capitalOf, provinceOf }
}

/// "8,848 m" -> 8848, for deciding which peak is taller.
func peakMeters(_ peak: MapPeak) -> Int {
    Int(peak.height.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: " m", with: "")) ?? 0
}

// MARK: - Run builder (mirrors places-quiz.html buildRun/buildFreeRun)

enum PlacesQuizRun {
    static let freePlaceIDs: Set<String> = ["kathmandu", "pokhara"]

    static func build(premium: Bool) -> [PQQuestion] {
        if !premium { return buildFree() }
        let places = MAP_PLACES.shuffled()
        var used = Set<String>()
        func take(_ pl: MapPlace) -> MapPlace { used.insert(pl.id); return pl }
        var qs: [PQQuestion] = []
        // 4 tap, 2 listen, 3 mcq-province (first 9 shuffled places).
        for pl in places.prefix(4) { qs.append(.tap(place: take(pl))) }
        for pl in places.dropFirst(4).prefix(2) { qs.append(.listen(place: take(pl))) }
        for pl in places.dropFirst(6).prefix(3) {
            let p = take(pl)
            let others = MAP_PROVINCES.filter { $0.id != p.province }.shuffled().prefix(3)
            let opts = ([MAP_PROVINCES.first { $0.id == p.province }! ] + others).shuffled()
            let correct = (MAP_PROVINCES.first { $0.id == p.province }?.name ?? "") + " Province"
            qs.append(.mcqProvince(place: p, options: opts.map { $0.name + " Province" }, correct: correct))
        }
        // 2 mcq-place: a province, then a place inside it.
        for pv in MAP_PROVINCES.shuffled().prefix(2) {
            let inP = MAP_PLACES.filter { $0.province == pv.id }
            let fresh = inP.filter { !used.contains($0.id) }
            let pool = fresh.isEmpty ? inP : fresh
            if let subject = pool.randomElement() {
                let subj = take(subject)
                // Distractors ALL come from OTHER provinces. A
                // same-province "distractor" is itself a right answer
                // to "which place is in X?" — that's how two right
                // answers ended up on one question.
                let other = MAP_PLACES.filter { $0.province != pv.id }.shuffled()
                let distractors = Array(other.prefix(3))
                let opts = ([subj] + distractors).shuffled()
                let correct = "\(subj.visual) \(subj.name)"
                qs.append(.mcqPlace(province: pv, place: subj, options: opts.map { "\($0.visual) \($0.name)" }, correct: correct))
            }
        }
        // 2 capitals: one of each direction.
        let capProvs = MAP_PROVINCES.shuffled().prefix(2)
        if let first = capProvs.first {
            let others = MAP_PROVINCES.filter { $0.id != first.id }.shuffled().prefix(3)
            let opts = ([first.capital] + others.map { $0.capital }).shuffled()
            qs.append(.capital(form: .capitalOf, province: first, options: opts, correct: first.capital))
        }
        if capProvs.count > 1 {
            let second = capProvs[1]
            let others = MAP_PROVINCES.filter { $0.id != second.id }.shuffled().prefix(3)
            let opts = ([second] + others).shuffled()
            let correct = second.name + " Province"
            qs.append(.capital(form: .provinceOf, province: second, options: opts.map { $0.name + " Province" }, correct: correct))
        }
        // 2 peaks: which mountain is taller?
        for _ in 0..<2 {
            let pair = MAP_PEAKS.shuffled().prefix(2)
            if pair.count == 2 { qs.append(.peaks(a: pair[0], b: pair[1])) }
        }
        return qs.shuffled()
    }

    private static func buildFree() -> [PQQuestion] {
        // Free = exactly 4 questions (Som, 2026-11-11): one tap and one
        // listening question covering the two free places between them,
        // one multiple-choice, and one mountain question.
        let free = MAP_PLACES.filter { freePlaceIDs.contains($0.id) }.shuffled()
        var qs: [PQQuestion] = []
        if let first = free.first { qs.append(.tap(place: first)) }
        if free.count > 1 { qs.append(.listen(place: free[1])) }
        if let any = free.randomElement() {
            let others = MAP_PROVINCES.filter { $0.id != any.province }.shuffled().prefix(3)
            let opts = ([MAP_PROVINCES.first { $0.id == any.province }! ] + others).shuffled()
            let correct = (MAP_PROVINCES.first { $0.id == any.province }?.name ?? "") + " Province"
            qs.append(.mcqProvince(place: any, options: opts.map { $0.name + " Province" }, correct: correct))
        }
        let pair = MAP_PEAKS.shuffled().prefix(2)
        if pair.count == 2 { qs.append(.peaks(a: pair[0], b: pair[1])) }
        return qs.shuffled()
    }
}

// MARK: - Province hints (same words as the website — a nudge, never the answer)

let PQ_PROVINCE_HINTS: [String: String] = [
    "koshi": "Look to the far east of the map — the sunrise side, under the tallest giants.",
    "madhesh": "Look along the flat southern plains, in the east.",
    "bagmati": "Look to the middle of the map, around the capital city.",
    "gandaki": "Look west of the middle — lakes and big mountains live there.",
    "lumbini": "Look to the southern plains in the west — a very famous birthplace is there.",
    "karnali": "Look to the big, wild mountains of the north-west.",
    "sudurpashchim": "Look as far west as the map goes."
]

// MARK: - The quiz

struct PlacesQuizView: View {
    @AppStorage("ghar.premium.unlocked") private var isUnlocked = false
    @AppStorage("ghar.xp.total") private var totalXP = 0
    @Environment(\.dismiss) private var dismiss

    @State private var phase: Phase = .start
    @State private var questions: [PQQuestion] = []
    @State private var idx = 0
    @State private var cleanCorrect = 0
    @State private var xpEarned = 0
    @State private var wrongs = 0
    @State private var solved = false
    @State private var hintShown = false
    @State private var feedback = ""
    @State private var feedbackGood = false
    @State private var factText = ""
    @State private var showFact = false
    @State private var player: AVPlayer?
    @State private var showingPaywall = false
    @State private var best = -1

    private enum Phase { case start, question, results }

    private var runLength: Int { isUnlocked ? 15 : 4 }
    private var bestKey: String { isUnlocked ? "ghar.placesquiz.bestPaid.v2" : "ghar.placesquiz.best.v2" }

    var body: some View {
        // The GeometryReader sits OUTSIDE the ScrollView and hands the
        // map width down. A GeometryReader INSIDE a ScrollView gets an
        // unbounded height proposal, which breaks the ScrollView's
        // content sizing — the page stops scrolling and the lower
        // questions/options can't be reached.
        GeometryReader { outer in
            ScrollView {
                VStack(spacing: 18) {
                    switch phase {
                    case .start: startScreen
                    case .question: questionScreen(mapWidth: outer.size.width - 32)
                    case .results: resultsScreen
                    }
                }
                .padding()
            }
        }
        .navigationTitle("🗺️ Places Quiz")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { best = UserDefaults.standard.object(forKey: bestKey) == nil ? -1 : UserDefaults.standard.integer(forKey: bestKey) }
        .sheet(isPresented: $showingPaywall) { PaywallView() }
    }

    // MARK: - Start

    private var startScreen: some View {
        VStack(spacing: 16) {
            Text("🗺️").font(.system(size: 56))
            Text("\(runLength) questions about the places on Danfe's map.")
                .font(.headline)
                .multilineTextAlignment(.center)
            Text("Tap provinces on the map, listen to names in Nepali, pick answers, and race the mountains\(isUnlocked ? " — plus the province capitals" : "").")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text("+5 XP for a clean answer · +2 XP after a miss.")
                .font(.subheadline).bold()
            if !isUnlocked {
                Text("🆓 Free version: 4 questions on Kathmandu & Pokhara, plus a mountain. Premium unlocks the full 15-question run — all 27 places and the capitals.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if best >= 0 {
                Text("🏅 Your best so far: \(best) / \(runLength)")
                    .font(.headline)
            }
            Button("▶ Start the quiz") { startRun() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .padding(.top, 24)
    }

    private func startRun() {
        questions = PlacesQuizRun.build(premium: isUnlocked)
        idx = 0
        cleanCorrect = 0
        xpEarned = 0
        phase = .question
        resetQuestionState()
        autoPlayCurrent()
    }

    // MARK: - Question

    private func questionScreen(mapWidth: CGFloat) -> some View {
        guard idx < questions.count else { return AnyView(EmptyView()) }
        let q = questions[idx]
        return AnyView(
            VStack(spacing: 16) {
                Text("Question \(idx + 1) of \(questions.count) · ✅ \(cleanCorrect) so far")
                    .font(.subheadline).bold()
                    .foregroundStyle(.secondary)
                // Visible stakes: the kid SEES the value drop the moment
                // a miss lands — +5 clean, +2 after.
                Text(wrongs == 0 ? "⭐ +5 XP" : "😅 +2 XP now")
                    .font(.headline)
                    .foregroundStyle(wrongs == 0 ? .green : .orange)
                questionBody(q, mapWidth: mapWidth)
                if hintShown {
                    Text("💡 \(hintText(for: q))")
                        .font(.subheadline)
                        .padding(10)
                        .background(Color.yellow.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                if !feedback.isEmpty {
                    Text(feedback)
                        .font(.headline)
                        .foregroundStyle(feedbackGood ? .green : .red)
                }
                if showFact && !factText.isEmpty {
                    Text("💡 \(factText)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if solved {
                    Button(idx >= questions.count - 1 ? "See my score 🏁" : "Next question →") {
                        idx += 1
                        if idx >= questions.count {
                            finishRun()
                        } else {
                            resetQuestionState()
                            autoPlayCurrent()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
        )
    }

    @ViewBuilder
    private func questionBody(_ q: PQQuestion, mapWidth: CGFloat) -> some View {
        switch q {
        case .tap(let place):
            tapQuestion(place: place, listenOnly: false, mapWidth: mapWidth)
        case .listen(let place):
            tapQuestion(place: place, listenOnly: true, mapWidth: mapWidth)
        case .mcqProvince(let place, let options, let correct):
            mcqProvinceQuestion(place: place, options: options, correct: correct)
        case .mcqPlace(let province, let place, let options, let correct):
            mcqPlaceQuestion(province: province, place: place, options: options, correct: correct)
        case .capital(let form, let province, let options, let correct):
            capitalQuestion(form: form, province: province, options: options, correct: correct)
        case .peaks(let a, let b):
            peaksQuestion(a: a, b: b)
        }
    }

    // MARK: - Tap / listen (the mini map)

    @ViewBuilder
    private func tapQuestion(place: MapPlace, listenOnly: Bool, mapWidth: CGFloat) -> some View {
        VStack(spacing: 14) {
            if listenOnly {
                Text("🔊 Listen to the name — then tap its province on the map!")
                    .font(.title3).bold()
                    .multilineTextAlignment(.center)
            } else {
                HStack(spacing: 8) {
                    Text(place.visual).font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Where is \(place.name)?")
                            .font(.title3).bold()
                        Text(place.nepali)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("Tap its province on the map.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Button("🔊 Hear the name") { playPlaceName(place) }
                .buttonStyle(.bordered)
            miniMap(correctProvince: place.province, width: mapWidth)
        }
    }

    /// The 7 province shapes, tappable — the same outlines as Danfe's
    /// map, scaled to the width handed down from the body's
    /// GeometryReader. No GeometryReader in here: one inside a
    /// ScrollView breaks the page's scrolling.
    private func miniMap(correctProvince: String, width: CGFloat) -> some View {
        let scale = width / 1000
        // Explicit return: a plain `-> some View` func with a `let`
        // above the view needs one — without it Swift sees no return
        // and the .frame's result as unused.
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(red: 0.87, green: 0.94, blue: 0.88))
            ForEach(MAP_PROVINCES) { prov in
                provincePath(prov)
                    .transform(CGAffineTransform(scaleX: scale, y: scale))
                    .fill(tappedColor(for: prov.id, correct: correctProvince))
                    .overlay(
                        provincePath(prov)
                            .transform(CGAffineTransform(scaleX: scale, y: scale))
                            .stroke(Color.white, lineWidth: 2)
                    )
                    .onTapGesture { onProvinceTap(prov.id, correct: correctProvince) }
            }
        }
        .frame(width: width, height: width * 0.56)
    }

    @State private var wrongProvince: String? = nil

    private func tappedColor(for provinceID: String, correct: String) -> Color {
        if solved && provinceID == correct { return .green }
        if wrongProvince == provinceID { return .red }
        return Color(hex: MAP_PROVINCES.first { $0.id == provinceID }?.colorHex ?? "#8BC34A")
    }

    private func onProvinceTap(_ tapped: String, correct: String) {
        guard !solved else { return }
        if tapped == correct {
            playPlaceName(currentPlace()!)
            onCorrect(fact: currentPlace()!.fact)
        } else {
            onWrongTap(hintProvince: correct)
            wrongProvince = tapped
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                if wrongProvince == tapped { wrongProvince = nil }
            }
            let name = MAP_PROVINCES.first { $0.id == tapped }?.name ?? ""
            feedback = "✗ That's \(name) — try again!"
            feedbackGood = false
        }
    }

    private func currentPlace() -> MapPlace? {
        guard idx < questions.count else { return nil }
        switch questions[idx] {
        case .tap(let p): return p
        case .listen(let p): return p
        case .mcqProvince(let p, _, _): return p
        case .mcqPlace(_, let p, _, _): return p
        default: return nil
        }
    }

    // MARK: - Multiple choice

    @ViewBuilder
    private func mcqProvinceQuestion(place: MapPlace, options: [String], correct: String) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                Text(place.visual).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Which province is \(place.name) in?")
                        .font(.title3).bold()
                    Text(place.nepali)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Button("🔊 Hear the name") { playPlaceName(place) }
                .buttonStyle(.bordered)
            // Options + correct arrive pre-built from the run builder
            // (same wording as the labels — "Bagmati Province").
            mcqButtons(options, correct: correct) { chosen in
                chosen == correct
            } fact: { place.fact }
        }
    }

    @ViewBuilder
    private func mcqPlaceQuestion(province: MapProvince, place: MapPlace, options: [String], correct: String) -> some View {
        VStack(spacing: 14) {
            Text("Which place is in \(province.name) Province?")
                .font(.title3).bold()
                .multilineTextAlignment(.center)
            // Options + correct arrive pre-built from the run builder:
            // exactly 4 (the right place + 3 distractors, one from the
            // same province), in the same wording as the labels.
            mcqButtons(options, correct: correct) { chosen in
                chosen == correct
            } fact: { place.fact }
        }
    }

    @ViewBuilder
    private func capitalQuestion(form: PQQuestion.CapitalForm, province: MapProvince, options: [String], correct: String) -> some View {
        VStack(spacing: 14) {
            let prompt = form == .capitalOf
                ? "What is the capital of \(province.name) Province?"
                : "Which province has \(province.capital) as its capital?"
            Text(prompt)
                .font(.title3).bold()
                .multilineTextAlignment(.center)
            // Options + correct arrive pre-built from the run builder.
            if form == .capitalOf {
                mcqButtons(options, correct: correct) { chosen in
                    chosen == correct
                } fact: { "\(province.name) Province — capital \(province.capital) (\(province.capitalNepali))." }
            } else {
                mcqButtons(options, correct: correct) { chosen in
                    chosen == correct
                } fact: { "\(province.capital) (\(province.capitalNepali)) is the capital of \(province.name) Province." }
            }
        }
    }

    @ViewBuilder
    private func peaksQuestion(a: MapPeak, b: MapPeak) -> some View {
        VStack(spacing: 14) {
            Text("Which mountain is taller?")
                .font(.title3).bold()
            Text("Pick the higher peak — the heights stay hidden until you answer!")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            let taller = peakMeters(a) > peakMeters(b) ? a : b
            let shorter = taller.name == a.name ? b : a
            // No shuffle here — the pair already arrives in a random
            // order from the run builder, and re-shuffling on every
            // render would move the buttons under the kid's finger.
            let options = [a, b]
            ForEach(options, id: \.name) { peak in
                optionButton(label: "🏔️ \(peak.name)", isCorrect: peak.name == taller.name, isDisabled: solved) {
                    if peak.name == taller.name {
                        onCorrect(fact: "\(taller.name) is \(taller.height) — taller than \(shorter.name) at \(shorter.height).")
                    } else {
                        onWrongTap(hintProvince: nil)
                        feedback = "✗ Not that one — try again!"
                        feedbackGood = false
                    }
                }
            }
        }
    }

    /// One multiple-choice row. `correct` is the label of the right
    /// answer; `isRight` decides it from the tapped label.
    @ViewBuilder
    private func mcqButtons(_ labels: [String], correct: String, isRight: @escaping (String) -> Bool, fact: @escaping () -> String) -> some View {
        ForEach(labels, id: \.self) { label in
            optionButton(label: label, isCorrect: label == correct, isDisabled: solved) {
                if isRight(label) {
                    if let place = currentPlace() { playPlaceName(place) }
                    onCorrect(fact: fact())
                } else {
                    onWrongTap(hintProvince: currentPlace()?.province)
                    feedback = "✗ Not that one — try again!"
                    feedbackGood = false
                }
            }
        }
    }

    @ViewBuilder
    private func optionButton(label: String, isCorrect: Bool, isDisabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label).font(.headline)
                Spacer()
                if solved && isCorrect { Text("✅") }
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(solved && isCorrect ? Color.green.opacity(0.15) : Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }

    // MARK: - Answer handling

    private func resetQuestionState() {
        wrongs = 0
        solved = false
        hintShown = false
        feedback = ""
        factText = ""
        showFact = false
        wrongProvince = nil
    }

    private func hintText(for q: PQQuestion) -> String {
        let provID: String?
        switch q {
        case .tap(let p): provID = p.province
        case .listen(let p): provID = p.province
        case .mcqProvince(let p, _, _): provID = p.province
        case .mcqPlace(let pv, _, _, _): provID = pv.id
        case .capital(_, let pv, _, _): provID = pv.id
        case .peaks: return "The taller one wins — think about which giant stands higher."
        }
        return PQ_PROVINCE_HINTS[provID ?? ""] ?? ""
    }

    private func onCorrect(fact: String) {
        solved = true
        let earned = wrongs == 0 ? 5 : 2
        // Daily cap (audit R4): Places pays through the shared
        // solo-game cap helper — 75 XP/day (one full Premium run,
        // ~3 free runs). award() returns what was actually paid
        // (0 once the cap is hit), and shares the cap with the
        // server so the web and the app draw from the same cap.
        let paid = SoloGameRewards.award(game: "places", xp: earned, maxPaidGames: 0, maxXP: 75)
        totalXP = UserDefaults.standard.integer(forKey: "ghar.xp.total")
        xpEarned += paid
        if wrongs == 0 { cleanCorrect += 1 }
        QuizStats.recordCorrect()
        QuizDing.play()
        feedback = paid > 0 ? "✅ Correct! +\(paid) XP" : "✅ Correct! (daily limit reached)"
        feedbackGood = true
        factText = fact
        showFact = true
    }

    private func onWrongTap(hintProvince: String?) {
        wrongs += 1
        QuizStats.recordWrong()
        // The website buzzes on every miss (playBuzz) — the app must
        // too, or a wrong tap feels like nothing happened.
        QuizBuzz.play()
        // First miss: a HINT up by the question — a nudge that helps
        // with the retry but never states the answer.
        if wrongs == 1 { hintShown = true }
    }

    private func autoPlayCurrent() {
        guard idx < questions.count else { return }
        switch questions[idx] {
        case .tap(let p):
            // The name plays by itself as the question arrives.
            playPlaceName(p)
        case .listen(let p):
            playPlaceName(p)
        case .mcqProvince(let p, _, _):
            playPlaceName(p)
        default:
            break
        }
    }

    // MARK: - Audio (the map name clips, already bundled)

    private func playPlaceName(_ place: MapPlace) {
        let base = GharAPI.baseURLString + "/audio/map/"
        guard let url = URL(string: base + place.id + "_name_np.m4a") else { return }
        let item = AVPlayerItem(url: url)
        if player == nil { player = AVPlayer() }
        player?.pause()
        player?.replaceCurrentItem(with: item)
        player?.play()
    }

    // MARK: - Results

    private func finishRun() {
        // Best score: clean answers only, kept per tier.
        let prev = UserDefaults.standard.object(forKey: bestKey) == nil ? -1 : UserDefaults.standard.integer(forKey: bestKey)
        if cleanCorrect > prev {
            UserDefaults.standard.set(cleanCorrect, forKey: bestKey)
        }
        best = max(prev, cleanCorrect)
        phase = .results
    }

    private var resultsScreen: some View {
        VStack(spacing: 16) {
            Text(cleanCorrect == questions.count ? "🏆" : "🎉").font(.system(size: 64))
            Text("You scored \(cleanCorrect) / \(questions.count) clean!")
                .font(.title2).bold()
                .multilineTextAlignment(.center)
            Text("+\(xpEarned) XP earned this run")
                .font(.headline)
            Text("🏅 Best: \(best) / \(questions.count)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if !isUnlocked {
                Text("Premium unlocks the full 15-question run — all 27 places and the capitals.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("See Premium") { showingPaywall = true }
                    .buttonStyle(.bordered)
            }
            Button("Play again") { startRun() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            Button("Done") { dismiss() }
                .buttonStyle(.bordered)
        }
        .padding(.top, 24)
    }
}
