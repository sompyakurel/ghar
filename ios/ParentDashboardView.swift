import SwiftUI
import Charts

/// Parent dashboard (Phase 5): the website's parent dashboard, ported
/// to the app — one card per child, straight from the server (GET
/// /accounts/me/overview, one call for everything). It shows what a
/// child did today, their progress, and everything that syncs across
/// devices.
///
/// Ask Bhunte stays WEBSITE-ONLY. The server returns an `ask_count`
/// in the Today section; this view deliberately never reads or shows
/// it, and there is no Ask history anywhere in the app.
///
/// All section structs are all-optional: the server returns raw DB
/// values, so a NULL column arrives as JSON null (the same null
/// behaviour that broke the first sync decode). A missing section
/// just renders as empty.
struct ParentDashboardView: View {
    let pack: ContentPack

    @EnvironmentObject private var auth: AuthService
    @Environment(\.dismiss) private var dismiss
    @AppStorage("ghar.account.childId") private var activeChildId = ""
    @AppStorage("ghar.account.childName") private var activeChildName = ""

    @State private var overview: OverviewResponse?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var expanded: Set<String> = []
    @State private var childToDelete: OverviewChild?
    // Add a learner, right here in the dashboard (2026-12-05): the only
    // way to add one used to be the sign-in screen, so a parent managing
    // learners here had to leave to add another. Same field as the
    // home-screen card — first name or nickname.
    @State private var showingAddChild = false
    @State private var newChildName = ""
    @State private var addingChild = false
    @State private var addChildError: String?
    @State private var showingSignIn = false
    // Streak reminders (2026-12-04): the parent's opt-in, and whether
    // notifications are denied in Settings (toggle can't deliver then).
    @State private var remindersOn = PushManager.shared.isEnabled
    @State private var permissionDenied = false
    @State private var gameNotificationsOn = PushManager.shared.isGameEnabled
    @State private var gamePermissionDenied = false
    // Weekly summary email (2026-12-06): the Sunday digest opt-in.
    // Backend has had it since Nov 17 (POST /accounts/digest-pref)
    // but the app never showed the toggle — only the website did.
    // On by default, like game notifications.
    @State private var weeklyEmailOn = false
    @State private var syncingDigestFromServer = false
    /// Whether the parent explicitly set the weekly-email toggle.
    /// Default-ON only applies while this is false; an explicit off
    /// is always respected. Mirrors PushManager's gameExplicit.
    /// @AppStorage (not a plain computed var) so it can be set from
    /// inside .onChange, where self is immutable — a computed var's
    /// setter counts as mutating self and won't compile there.
    @AppStorage("ghar.digestExplicit") private var digestExplicit = false

    // MARK: - Lookups (from the pack + the unified shop catalog)

    private var deckTitle: [String: String] {
        Dictionary(uniqueKeysWithValues: pack.decks.map { ($0.id, $0.title) })
    }

    private var missionTitle: [String: (en: String, ne: String)] {
        var out: [String: (en: String, ne: String)] = [:]
        for m in pack.missions { out[m.id] = (m.titleEn, m.titleNe) }
        for m in TeenMissions.all { out[m.id] = (m.titleEn, m.titleNe) }
        return out
    }

    private var totalMissions: Int { pack.missions.count + TeenMissions.all.count }

    private var wordName: [String: String] {
        var out: [String: String] = [:]
        for d in pack.decks {
            for w in d.words {
                out[w.id] = w.devanagari + (w.romanized.isEmpty ? "" : " (\(w.romanized))")
            }
        }
        return out
    }

    private var placeName: [String: String] {
        Dictionary(uniqueKeysWithValues: MAP_PLACES.map { ($0.id, $0.name + " · " + $0.nepali) })
    }

    /// The unified shop catalog (32 items) + the 6 Mystery treasures,
    /// for the dashboard's name chips. Kept in step with ContentView's
    /// shopItems by hand — if a shop item is renamed there, rename it
    /// here too.
    private static let shopNames: [String: (icon: String, ne: String, en: String)] = [
        "diyo": ("🪔", "दियो", "Diyo lamp"),
        "windows": ("🪟", "झ्याल", "Windows"),
        "tulsi": ("🪴", "तुलसी", "Tulsi plant"),
        "sayapatri": ("🌼", "सयपत्री", "Marigold"),
        "door": ("🚪", "ढोका", "Door"),
        "jamara": ("🌱", "जमरा", "Jamara"),
        "flags": ("🚩", "प्रार्थना झण्डा", "Prayer flags"),
        "rangoli": ("🎨", "रंगोली", "Rangoli"),
        "mala": ("🌸", "माला", "Garland"),
        "buddy": ("🦜", "सुगा", "Suga (Parrot)"),
        "suga": ("🦜", "सुगा", "Suga (Parrot)"),
        "changa": ("🪁", "चङ्गा", "Kite"),
        "himal": ("🏔️", "हिमाल", "Himalayas"),
        "ghanta": ("🔔", "घण्टा", "Temple bell"),
        "mandir": ("🛕", "मन्दिर", "Temple"),
        "mainbatti": ("🕯️", "मैनबत्ती", "Candle"),
        "football": ("⚽", "फुटबल", "Football"),
        "chiya": ("🍵", "चिया", "Tea"),
        "tasbir": ("🖼️", "तस्वीर", "Picture"),
        "phool": ("💐", "फूल", "Flowers"),
        "khelauna": ("🧸", "खेलौना", "Teddy toy"),
        "ghadi": ("🕰️", "घडी", "Clock"),
        "kursi": ("🪑", "कुर्सी", "Chair"),
        "laltin": ("🏮", "लालटिन", "Lantern"),
        "radio": ("📻", "रेडियो", "Radio"),
        "kitab": ("📚", "किताब", "Books"),
        "mayur": ("🦚", "मयूर", "Peacock"),
        "madal": ("🥁", "मादल", "Madal drum"),
        "hatti": ("🐘", "हात्ती", "Elephant statue"),
        "garden": ("🌻", "बगैंचा", "Garden"),
        "chautari": ("🌳", "चौतारी", "Resting platform"),
        "sofa": ("🛋️", "सोफा", "Sofa"),
        "bed": ("🛏️", "ओछ्यान", "Bed"),
        "guleyli": ("🏹", "गुलेली", "Slingshot"),
        "nanglo": ("🧺", "नाङ्लो", "Woven tray"),
        "charkha": ("☸️", "चर्खा", "Spinning wheel"),
        "khukuri": ("🗡️", "खुकुरी", "Khukuri knife"),
        "sarangi": ("🎻", "सारंगी", "Sarangi fiddle"),
        "karuwa": ("🏺", "करुवा", "Water pitcher"),
    ]

    private static let gameLabels: [String: String] = [
        "balloon": "Balloon Pop", "baghchal": "Bagh-Chal", "chess": "Chess",
        "memory": "Memory Match", "scramble": "Word Scramble", "fetch": "Fetch",
        "places": "Places Quiz", "househunt": "House Hunt", "suga_talk": "Talk to Suga",
    ]

    private static let diffLabels: [String: String] = [
        "easy": "Easy", "med": "Medium", "hard": "Hard",
    ]

    // MARK: - Body

    var body: some View {
        NavigationStack {
            Group {
                if !auth.isSignedIn {
                    VStack(spacing: 16) {
                        Text("👨‍👩‍👧")
                            .font(.system(size: 48))
                        Text("Sign in to see your children's progress")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        Text("The dashboard reads each learner's progress from your Ghar account — the same record the website shows.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Sign in") { showingSignIn = true }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding()
                } else if let overview {
                    dashboardList(overview)
                } else if isLoading {
                    ProgressView("Loading progress…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 12) {
                        Text("Couldn't load the dashboard.")
                            .font(.headline)
                        if let errorMessage {
                            Text(errorMessage)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        Button("Try again") { Task { await load() } }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding()
                }
            }
            .navigationTitle("Parent Dashboard")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                await load()
                // Default game notifications on when the dashboard opens,
                // not just when the game card scrolls into view — the
                // card's own .task only runs once it's on screen, so a
                // parent who already allowed notifications (in Settings,
                // or before sign-in) would otherwise see the toggle off
                // until they scrolled down to it. This no-ops when the
                // parent already chose, when it's already on, or when
                // permission isn't granted.
                await PushManager.shared.defaultGameNotificationsIfAllowed()
                // Streak reminders too: default them on when
                // notifications are allowed, same as game pings.
                await PushManager.shared.defaultStreakRemindersIfAllowed()
                // Weekly summary email: default it on the first time
                // the dashboard opens, until the parent explicitly
                // turns it off. Same rule as game notifications — an
                // explicit off is always respected, never overridden.
                await defaultWeeklyEmailIfNeeded()
            }
            .sheet(isPresented: $showingSignIn) { SignInView() }
            .onChange(of: auth.isSignedIn) { _, signedIn in
                if signedIn {
                    Task {
                        await load()
                        await PushManager.shared.defaultGameNotificationsIfAllowed()
                        await PushManager.shared.defaultStreakRemindersIfAllowed()
                        await defaultWeeklyEmailIfNeeded()
                    }
                } else {
                    overview = nil
                }
            }
            .alert("Delete this learner?", isPresented: .init(
                get: { childToDelete != nil },
                set: { if !$0 { childToDelete = nil } }
            )) {
                Button("Delete", role: .destructive) {
                    if let child = childToDelete {
                        Task { await deleteChild(child) }
                    }
                }
                Button("Cancel", role: .cancel) { childToDelete = nil }
            } message: {
                if let child = childToDelete {
                    Text("Delete \(child.name)'s profile? Their progress, leaderboard place, and everything synced for them will be permanently removed. This cannot be undone.")
                }
            }
        }
    }

    // MARK: - Loading

    private func load() async {
        guard auth.isSignedIn else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let data = try await AuthService.shared.authorizedData(path: "/accounts/me/overview", method: "GET", jsonBody: nil)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let decoded = try decoder.decode(OverviewResponse.self, from: data)
            overview = decoded
            // Weekly email toggle follows the server value without tripping
            // the user-change handler (which would falsely set digestExplicit).
            syncingDigestFromServer = true
            weeklyEmailOn = decoded.digestOptIn ?? false
            // onChange runs after this update, not during it — clear the
            // guard next runloop turn or it protects nothing.
            DispatchQueue.main.async { syncingDigestFromServer = false }
        } catch {
            // A decode failure names the field (e.g. "writing.tracexp"),
            // so a shape mismatch can be fixed instead of guessed at.
            errorMessage = (error as? AuthError)?.message ?? Self.decodeErrorMessage(error)
        }
    }

    private func deleteChild(_ child: OverviewChild) async {
        childToDelete = nil
        do {
            _ = try await AuthService.shared.authorizedData(
                path: "/accounts/children/\(child.id)", method: "DELETE", jsonBody: nil)
            SyncEngine.shared.forgetHouseHunt(childId: child.id)
            if activeChildId == child.id {
                SyncEngine.shared.wipeLocalProgress(preservingHouseHunt: false)
                activeChildId = ""
                activeChildName = ""
            }
            await auth.refreshMe()
            await load()
        } catch {
            errorMessage = (error as? AuthError)?.message ?? error.localizedDescription
        }
    }

    // MARK: - Dashboard list

    private func dashboardList(_ overview: OverviewResponse) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                if let errorMessage {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let email = overview.email {
                    Text("Signed in as \(email)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if overview.children.isEmpty {
                    Text("No learners yet — add one below to get started.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(overview.children) { child in
                    childCard(child)
                }
                dinnerTableWordsCard
                // Add a learner here in the dashboard. The new learner
                // becomes active on the spot (same as the sign-in
                // screen), and the list refreshes so they appear
                // immediately. The server caps learners at 20 per
                // account — if that's hit, the error names it.
                if showingAddChild {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("First name or nickname", text: $newChildName)
                            .autocapitalization(.words)
                            .disableAutocorrection(true)
                            .textFieldStyle(.roundedBorder)
                        if let addChildError {
                            Text(addChildError)
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        }
                        Button("Add learner") {
                            Task {
                                let name = newChildName.trimmingCharacters(in: .whitespaces)
                                guard !name.isEmpty else { return }
                                addingChild = true
                                addChildError = nil
                                defer { addingChild = false }
                                if let child = await auth.createChild(name: name) {
                                    newChildName = ""
                                    showingAddChild = false
                                    await SyncEngine.shared.switchToChild(childId: child.id, name: child.name)
                                    await load()
                                } else {
                                    addChildError = auth.errorMessage ?? "Couldn't add that learner — try again."
                                }
                            }
                        }
                        .disabled(newChildName.trimmingCharacters(in: .whitespaces).isEmpty || addingChild || auth.isLoading)
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Button("Add a learner") { showingAddChild = true }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                streakReminderCard()
                gameNotificationsCard()
                weeklyEmailCard()
            }
            .padding()
        }
        .refreshable { await load() }
        .onChange(of: remindersOn) { _, newValue in
            Task {
                if newValue {
                    // Turning on asks the system for permission first.
                    // If the parent says no, the toggle drops back off
                    // with a note pointing at Settings.
                    let ok = await PushManager.shared.enable()
                    if !ok {
                        remindersOn = false
                        permissionDenied = true
                    } else {
                        permissionDenied = false
                    }
                } else if PushManager.shared.isEnabled {
                    // Only unregister when it was actually on — the
                    // permission-denied path above also sets the toggle
                    // off, and that must not fire a stray DELETE.
                    await PushManager.shared.disable()
                    permissionDenied = false
                }
            }
        }
        .onChange(of: gameNotificationsOn) { _, newValue in
            Task {
                if newValue {
                    // Same permission-first flow as streak reminders.
                    // Skip when it's already on — turning on streak
                    // reminders can default game notifications on in the
                    // background, and re-enabling would just re-POST.
                    guard !PushManager.shared.isGameEnabled else { return }
                    let ok = await PushManager.shared.enableGame()
                    if !ok {
                        gameNotificationsOn = false
                        gamePermissionDenied = true
                    } else {
                        gamePermissionDenied = false
                    }
                } else if PushManager.shared.isGameEnabled {
                    await PushManager.shared.disableGame()
                    gamePermissionDenied = false
                }
            }
        }
        .onChange(of: weeklyEmailOn) { _, newValue in
            guard !syncingDigestFromServer else { return }
            Task {
                // The parent explicitly set it (on or off) — record
                // that so the default-on never overrides their choice.
                digestExplicit = true
                await setDigestPref(newValue)
            }
        }
        .onReceive(PushManager.shared.$isGameEnabled) { gameNotificationsOn = $0 }
        // Streak toggle follows the manager too: the default-on can
        // flip isEnabled after the .task below already read it, so
        // without this the toggle would show off while streaks are
        // actually on. Mirrors the game onReceive above.
        .onReceive(PushManager.shared.$isEnabled) { remindersOn = $0 }
        .task {
            // If the parent denied notifications in Settings, the toggle
            // can't deliver — show it off with the Settings note.
            let status = await PushManager.shared.authorizationStatus()
            if status == .denied {
                remindersOn = false
                permissionDenied = true
                gameNotificationsOn = false
                gamePermissionDenied = true
            } else {
                remindersOn = PushManager.shared.isEnabled
                await PushManager.shared.syncGamePref()
                gameNotificationsOn = PushManager.shared.isGameEnabled
            }
        }
    }

    // MARK: - Streak reminders (2026-12-04)

    /// The parent's opt-in for the 7 PM streak reminder. Parent-gated:
    /// the permission prompt only ever appears from this toggle, never
    /// on first launch. One reminder per child per day, at most, and
    /// only when the child's streak is at risk.
    private func streakReminderCard() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Streak reminders", isOn: $remindersOn)
                .font(.headline)
            Text("One reminder at 7 PM if your child hasn't practiced today and their streak is at risk. At most one per child per day.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if permissionDenied {
                Text("Notifications are off for Ghar — turn them on in Settings to get reminders.")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Duel-game notifications (2026-12-04)

    /// The parent's opt-in for friend-game pushes: a challenge, your
    /// turn in a board game, or a duel result. Separate from streak
    /// reminders — the server only sends these when this toggle is on
    /// (parent_prefs.game_notify). The notification lands on the
    /// player's own phone and says 'your turn', and tapping it opens
    /// that game.
    private func gameNotificationsCard() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Game notifications", isOn: $gameNotificationsOn)
                .font(.headline)
            Text("Get a notification when a friend challenges your child, when it's their turn in Chess or Bagh-Chal, or when a duel finishes. Tap it to jump straight into that game. On by default once notifications are allowed — turn it off here any time.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if gamePermissionDenied {
                Text("Notifications are off for Ghar — turn them on in Settings to get game alerts.")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Weekly summary email (2026-12-06)

    /// The parent's opt-in for the Sunday digest email: one email a
    /// week (Sundays 9 AM ET) with each child's XP, streak, and what
    /// they practiced. The backend has offered it since Nov 17
    /// (digest_opt_in + POST /accounts/digest-pref) but only the
    /// website dashboard showed the toggle — the app never did.
    /// On by default, like game notifications; turn it off here.
    private func weeklyEmailCard() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Weekly summary email", isOn: $weeklyEmailOn)
                .font(.headline)
            Text("One email every Sunday with your child's week — XP earned, streak, and what they practiced. Sent to \(overview?.email ?? "your email"). On by default — turn it off here any time.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    /// Post the weekly-email preference to the server.
    /// POST /accounts/digest-pref {opt_in}. The server mints the
    /// unsubscribe token on opt-in and clears it on opt-out.
    private func setDigestPref(_ on: Bool) async {
        do {
            let body = try JSONSerialization.data(withJSONObject: ["opt_in": on])
            _ = try await AuthService.shared.authorizedData(
                path: "/accounts/digest-pref", method: "POST", jsonBody: body)
        } catch {
            // The toggle already moved; a failed post leaves the server
            // behind the UI. Surface it so the parent knows to retry.
            errorMessage = (error as? AuthError)?.message ?? error.localizedDescription
        }
    }

    /// Default the weekly email on the first time the dashboard opens.
    /// Only while the parent never explicitly set it (on or off) and
    /// the server still has it off. Flipping the toggle posts it via
    /// the onChange above, so this only ever fires once.
    private func defaultWeeklyEmailIfNeeded() async {
        guard auth.isSignedIn else { return }
        guard !digestExplicit else { return }
        guard overview?.digestOptIn == false else { return }
        weeklyEmailOn = true
    }

    // MARK: - Child card

    private func childCard(_ child: OverviewChild) -> some View {
        let progress = child.progress
        let missions = child.missions ?? [:]
        let verifiedCount = missions.values.filter { $0 == "verified" }.count
        let doneDecks = pack.decks.filter { deck in
            (progress?.heard?[deck.id] ?? []).count >= deck.words.count && !deck.words.isEmpty
        }
        let isActive = activeChildId == child.id
        let isOpen = expanded.contains(child.id)

        return VStack(alignment: .leading, spacing: 12) {
            // Header: name + XP + active / learn-as button.
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(child.name)
                        .font(.title3)
                        .bold()
                    Text("⭐ \(child.xp ?? progress?.xp ?? 0) XP · 📜 \(doneDecks.count) of \(pack.decks.count) lessons done")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(isActive ? "✓ Learning as \(child.name)" : "Learn as \(child.name) →") {
                    // Switch through SyncEngine: it syncs the outgoing
                    // learner out, wipes the local keys, then merges
                    // the incoming learner in (Gemini audit #1).
                    Task { await SyncEngine.shared.switchToChild(childId: child.id, name: child.name) }
                }
                .buttonStyle(.bordered)
                .font(.subheadline)
            }

            // Today strip.
            todayStrip(child)

            Button(isOpen ? "Show less ▴" : "Show everything ▾") {
                if isOpen { expanded.remove(child.id) } else { expanded.insert(child.id) }
            }
            .font(.subheadline)

            if isOpen {
                Divider()
                progressSection(child, missions: missions, verifiedCount: verifiedCount, doneDecks: doneDecks)
                Divider()
                syncedSection(child)
            }

            // Certificate line + delete stay outside the fold.
            if let earned = progress?.certEarnedAt, earned > 0 {
                Text("📜 Certificate earned \(Date(timeIntervalSince1970: earned).formatted(date: .long, time: .omitted))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Button("Delete \(child.name)'s profile", role: .destructive) {
                childToDelete = child
            }
            .font(.subheadline)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Today strip

    private func todayStrip(_ child: OverviewChild) -> some View {
        let td = child.today
        var parts: [String] = []
        if let gained = td?.xpGained, gained > 0 { parts.append("⭐ +\(gained) XP") }
        if let streak = td?.streakCount, streak > 0 {
            parts.append("🔥 \(streak)-day streak")
        }
        if td?.dailyQuizDone == true { parts.append("⚡ Daily Quiz Blitz done") }
        if let attempted = td?.quizAttempted, attempted > 0 {
            parts.append("❓ Quiz: \(td?.quizCorrect ?? 0) of \(attempted) right")
        }
        if let done = td?.decksCompleted, !done.isEmpty {
            parts.append("📚 Finished: " + done.map { deckTitle[$0] ?? pretty($0) }.joined(separator: ", "))
        }
        let practiced = (td?.decksPracticed ?? []).filter { p in
            !(td?.decksCompleted ?? []).contains(p.deckId)
        }
        if !practiced.isEmpty {
            parts.append("✏️ Practiced: " + practiced.map { deckTitle[$0.deckId] ?? pretty($0.deckId) }.joined(separator: ", "))
        }
        if let games = td?.games, !games.isEmpty {
            parts.append("🎮 Played: " + games.map { Self.gameLabels[$0.game] ?? pretty($0.game) }.joined(separator: ", "))
        }
        if let done = td?.missionsDone, !done.isEmpty {
            parts.append("🎯 Missions: " + done.map { missionTitle[$0]?.en ?? pretty($0) }.joined(separator: ", "))
        }
        if let places = td?.mapPlacesFound, !places.isEmpty {
            parts.append("🗺️ New map places: " + places.map { pretty($0) }.joined(separator: ", "))
        }
        // NOTE: `ask_count` is in the server's Today payload and is
        // deliberately NOT read here — Ask Bhunte history never appears
        // in the app.
        return VStack(alignment: .leading, spacing: 4) {
            Text("📅 Today")
                .font(.headline)
            Text(parts.isEmpty ? "No learning recorded yet today." : parts.joined(separator: " · "))
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Dinner Table Words (offline parent bridge)

    private var dinnerTableWordsCard: some View {
        let allWords = pack.decks.flatMap { $0.words }
        let byID = Dictionary(allWords.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let missedIDs = QuizMissed.all.sorted { $0.value > $1.value }.map(\.key)
        let shakyWords: [Word] = missedIDs.compactMap { byID[$0] }.prefix(5).map { $0 }
        let displayWords: [Word] = shakyWords.isEmpty
            ? Array(allWords.filter { $0.hasAudio ?? true }.prefix(5))
            : shakyWords
        let isShaky = !shakyWords.isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("🍽️ Dinner Table Words")
                    .font(.headline)
                Spacer()
                Text(isShaky ? "Shaky words" : "Quick practice")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(isShaky
                 ? "Words missed recently on this device — tap to hear and practice together at dinner or in the car."
                 : "Tap any word to hear it out loud and practice together offline.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(displayWords) { word in
                Button {
                    if word.hasAudio ?? true, !word.audioUrl.isEmpty {
                        DuelAudio.play(audioUrl: word.audioUrl)
                    } else {
                        NepaliSpeaker.say(nepali: word.devanagari, romanized: word.romanized)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "speaker.wave.2.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(word.devanagari) · \(word.romanized)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(word.english)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            }
        }
        .padding()
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Progress section

    private func progressSection(_ child: OverviewChild, missions: [String: String], verifiedCount: Int, doneDecks: [Deck]) -> some View {
        let progress = child.progress
        let quizCorrect = child.quizStats?.correctTotal ?? 0
        let quizBest = child.quizStats?.streakBest ?? 0
        let dayStreak = child.streak?.count ?? 0
        let shopItems = child.shop?.items ?? []
        let treasures = child.mystery?.items ?? []
        let missionOrder = pack.missions.map { $0.id } + TeenMissions.all.map { $0.id }

        let totalWords = max(pack.decks.reduce(0) { $0 + $1.words.count }, 1)
        let heardCount = progress?.heard?.values.reduce(0) { $0 + $1.count } ?? 0
        let totalDecks = max(pack.decks.count, 1)
        let totalMissions = max(missionOrder.count, 1)
        let totalMap = max(MAP_PLACES.count, 1)
        let mapFound = child.map?.found?.count ?? 0
        let chartRows: [(label: String, pct: Double, color: Color)] = [
            ("Lessons", min(Double(doneDecks.count) / Double(totalDecks), 1.0) * 100, .blue),
            ("Words", min(Double(heardCount) / Double(totalWords), 1.0) * 100, .green),
            ("Missions", min(Double(missions.count) / Double(totalMissions), 1.0) * 100, .orange),
            ("Nepal Map", min(Double(mapFound) / Double(totalMap), 1.0) * 100, .purple),
        ]

        return VStack(alignment: .leading, spacing: 10) {
            Text("Progress")
                .font(.headline)
            Chart(chartRows, id: \.label) { row in
                BarMark(
                    x: .value("Percent", row.pct),
                    y: .value("Area", row.label)
                )
                .foregroundStyle(row.color.gradient)
                .cornerRadius(6)
                .annotation(position: .trailing, alignment: .leading) {
                    Text("\(Int(row.pct.rounded()))%")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .chartXScale(domain: 0...115)
            .chartXAxis(.hidden)
            .frame(height: 120)
            statRow("Total XP", value: "\(child.xp ?? progress?.xp ?? 0)")
            statRow("Lessons done", value: "\(doneDecks.count) of \(pack.decks.count)")
            statRow("Missions completed", value: "\(missions.count) of \(totalMissions)" + (verifiedCount > 0 ? " · \(verifiedCount) ⭐ verified" : ""))
            statRow("Quiz answers right", value: "\(quizCorrect)")
            statRow("Best quiz streak", value: "\(quizBest) in a row")
            statRow("Day streak", value: dayStreak == 1 ? "1 day" : "\(dayStreak) days")
            Text("Quiz answers, best streak, and day streak sync across devices.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("Lessons completed")
                .font(.headline)
                .padding(.top, 4)
            chips(doneDecks.map { "✓ " + $0.title }, empty: "No lessons finished yet.")

            Text("Missions completed")
                .font(.headline)
                .padding(.top, 4)
            chips(missionOrder.filter { missions[$0] != nil }.map { id in
                let t = missionTitle[id]
                return (missions[id] == "verified" ? "⭐ " : "✓ ") + (t?.en ?? pretty(id)) + (t?.ne.isEmpty == false ? " · \(t!.ne)" : "")
            }, empty: "No missions finished yet.")

            Text("Shop items owned")
                .font(.headline)
                .padding(.top, 4)
            chips(shopItems.map { shopChip($0) }, empty: "Nothing bought from the shop yet.")

            Text("Mystery treasures earned")
                .font(.headline)
                .padding(.top, 4)
            chips(treasures.map { shopChip($0) }, empty: "No Mystery Box treasures yet — one box is earned per 3 lessons.")
        }
    }

    // MARK: - Synced section

    private func syncedSection(_ child: OverviewChild) -> some View {
        let map = child.map
        let foundPlaces = map?.found ?? []
        let rewarded = child.deckRewards?.rewarded ?? []
        let writing = child.writing
        let traced = writing?.traced ?? []
        let doneWords = writing?.done ?? []
        let suga = child.suga
        let taught = suga?.taught ?? []
        let myghar = child.myghar
        let games = child.games
        let identity = child.identity
        let myname = child.myname

        return VStack(alignment: .leading, spacing: 10) {
            Text("Synced across devices")
                .font(.headline)
            Text("This is what's stored on the server for \(child.name) — the same on every device they sign in on.")
                .font(.caption)
                .foregroundStyle(.secondary)

            statRow("Danfe map places found", value: "\(foundPlaces.count) of 27" + (map?.explorerAwarded == true ? " · 🏆 Nepal Explorer badge earned" : ""))
            chips(foundPlaces.map { "📍 " + (placeName[$0] ?? pretty($0)) }, empty: "No places found on the map yet.")

            statRow("Decks that paid +25 XP", value: "\(rewarded.count) of \(pack.decks.count)")
            chips(rewarded.map { "⭐ " + (deckTitle[$0] ?? pretty($0)) }, empty: "No deck completion bonus paid yet.")

            statRow("Writing — traced / Try-It passed", value: "\(traced.count) traced · \(doneWords.count) passed" + ((writing?.boxes ?? 0) > 0 ? " · \(writing!.boxes!) Mystery Box\(writing!.boxes! == 1 ? "" : "es") from writing" : ""))
            chips(doneWords.map { "✍️ " + (wordName[$0] ?? pretty($0)) }, empty: "No words passed Try-It yet.")

            statRow("Suga the parrot", value: "taught \(taught.count) word\(taught.count == 1 ? "" : "s") · fed \(suga?.fedCount ?? 0) time\((suga?.fedCount ?? 0) == 1 ? "" : "s")" + ((suga?.fedDate?.isEmpty == false) ? " · last fed \(suga!.fedDate!)" : ""))
            chips(taught.map { "🦜 " + pretty($0) }, empty: "Suga hasn't been taught any words yet.")

            statRow("My Ghar", value: "dog: \(myghar?.dogName ?? "—") · house: \(myghar?.houseName ?? "—")" + ((myghar?.layout?.count ?? 0) > 0 ? " · \(myghar!.layout!.count) room item\((myghar!.layout!.count == 1) ? "" : "s") placed" : ""))
            statRow("Leaderboard", value: "\(identity?.nickname ?? "—")" + ((identity?.groupName?.isEmpty == false) ? " · \(identity!.groupName!)" : "") + ((identity?.groupCode?.isEmpty == false) ? " (\(identity!.groupCode!))" : ""))
            statRow("My Name", value: "\(myname?.english ?? "—")" + ((myname?.devanagari?.isEmpty == false) ? " · \(myname!.devanagari!)" : ""))

            if let gameRows = gameRows(games), !gameRows.isEmpty {
                Text("Games")
                    .font(.headline)
                    .padding(.top, 4)
                ForEach(gameRows, id: \.label) { row in
                    statRow(row.label, value: row.value)
                }
            }

            Text("Friend games")
                .font(.headline)
                .padding(.top, 4)
            Text("Friend games live on the Leaderboard tab — this dashboard shows solo progress only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Helpers

    private func gameRows(_ games: OverviewGames?) -> [(label: String, value: String)]? {
        guard let games else { return nil }
        var rows: [(label: String, value: String)] = []
        // Fixed order — dictionary iteration is unordered.
        for game in ["balloon", "baghchal", "chess", "memory", "scramble", "fetch"] {
            guard let label = Self.gameLabels[game] else { continue }
            let d = games.daily?[game]
            var parts: [String] = []
            if let d, d.day != nil {
                var today = "today: "
                if let paid = d.paid { today += "\(paid) paid" }
                if let xp = d.xpToday { today += (d.paid != nil ? " · " : "") + "\(xp) XP" }
                if let day = d.day { today += " (\(day))" }
                parts.append(today)
            }
            if let best = games.best?[game] { parts.append("best: \(best)") }
            if let diffs = games.bestByDiff?[game] {
                for (df, v) in diffs.sorted(by: { $0.key < $1.key }) {
                    parts.append("best \(Self.diffLabels[df] ?? df): \(v)" + (game == "memory" ? " moves" : ""))
                }
            }
            if !parts.isEmpty { rows.append((label, parts.joined(separator: " · "))) }
        }
        return rows.isEmpty ? nil : rows
    }

    private func shopChip(_ id: String) -> String {
        if let s = Self.shopNames[id] { return "\(s.icon) \(s.ne) — \(s.en)" }
        return pretty(id)
    }

    private func statRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .bold()
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private func chips(_ items: [String], empty: String) -> some View {
        Group {
            if items.isEmpty {
                Text(empty)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ChipFlow(items: items)
            }
        }
    }

    private func pretty(_ s: String) -> String {
        s.replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression)
            .split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// Turns a DecodingError into "field.path — what was wrong", so a
    /// shape mismatch names the field instead of just saying the data
    /// "isn't in the correct format".
    private static func decodeErrorMessage(_ error: Error) -> String {
        guard let decodingError = error as? DecodingError else {
            return error.localizedDescription
        }
        switch decodingError {
        case .typeMismatch(let type, let context):
            return "Couldn't read \(context.codingPath.map { $0.stringValue }.joined(separator: ".")) — expected \(type), got something else."
        case .keyNotFound(let key, let context):
            return "Couldn't read \(context.codingPath.map { $0.stringValue }.joined(separator: ".")) — missing key '\(key.stringValue)'."
        case .valueNotFound(let type, let context):
            return "Couldn't read \(context.codingPath.map { $0.stringValue }.joined(separator: ".")) — missing \(type)."
        case .dataCorrupted(let context):
            return "Couldn't read the dashboard data — \(context.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }
}

// MARK: - Overview decoding (GET /accounts/me/overview)

struct OverviewResponse: Decodable {
    let email: String?
    let unlocked: Bool?
    // Weekly summary email (2026-12-06): the server's digest_opt_in
    // for this parent. The backend has had it since Nov 17, but the
    // app never read it — only the website dashboard showed the
    // toggle. Snake-case converts to digestOptIn via the decoder.
    let digestOptIn: Bool?
    let children: [OverviewChild]
}

struct OverviewChild: Decodable, Identifiable {
    let id: String
    let name: String
    let xp: Int?
    let quizFreeUsed: Int?
    let progress: OverviewProgress?
    let missions: [String: String]?
    let shop: OverviewItems?
    let mystery: OverviewItems?
    let streak: OverviewStreak?
    let quizStats: OverviewQuizStats?
    let today: OverviewToday?
    let map: OverviewMap?
    let deckRewards: OverviewDeckRewards?
    let writing: OverviewWriting?
    let suga: OverviewSuga?
    let myghar: OverviewMyGhar?
    let games: OverviewGames?
    let identity: OverviewIdentity?
    let myname: OverviewMyName?
}

struct OverviewProgress: Decodable {
    let childId: String?
    let name: String?
    let xp: Int?
    let xpSpent: Int?
    let spendable: Int?
    let quizFreeUsed: Int?
    let certEarnedAt: Double?
    let heard: [String: [String]]?
}

struct OverviewItems: Decodable {
    let items: [String]?
}

struct OverviewStreak: Decodable {
    let count: Int?
    let lastDay: String?
    let dailyDone: String?
    let dailyQuizDate: String?
    let dailyQuizCount: Int?
}

struct OverviewQuizStats: Decodable {
    let streakBest: Int?
    let correctTotal: Int?
    let today: OverviewQuizDay?
}

struct OverviewQuizDay: Decodable {
    let day: String?
    let correct: Int?
    let attempted: Int?
}

struct OverviewToday: Decodable {
    let day: String?
    let xpGained: Int?
    let decksCompleted: [String]?
    let decksPracticed: [OverviewPracticedDeck]?
    let games: [OverviewTodayGame]?
    let quizCorrect: Int?
    let quizAttempted: Int?
    let missionsDone: [String]?
    let mapPlacesFound: [String]?
    let streakCount: Int?
    let dailyQuizDone: Bool?
    // askCount is in the payload but deliberately NOT decoded into a
    // used property — Ask Bhunte history never appears in the app.
}

struct OverviewPracticedDeck: Decodable {
    let deckId: String
    let heardTotal: Int?
}

struct OverviewTodayGame: Decodable {
    let game: String
    let paid: Int?
    let xpToday: Int?
}

struct OverviewMap: Decodable {
    let found: [String]?
    let explorerAwarded: Bool?
}

struct OverviewDeckRewards: Decodable {
    let rewarded: [String]?
}

struct OverviewWriting: Decodable {
    let traced: [String]?
    let done: [String]?
    // tracexp is the LIST of word ids that already paid their +2
    // Trace XP, and boxesGranted the LIST of sections that already
    // paid their Mystery Box — not counts. (Declaring them as Int
    // broke the whole dashboard decode: the server sends arrays.)
    let tracexp: [String]?
    let boxesGranted: [String]?
    let boxes: Int?
}

struct OverviewSuga: Decodable {
    let taught: [String]?
    let fedDate: String?
    let fedCount: Int?
    let name: String?
}

struct OverviewMyGhar: Decodable {
    let dogName: String?
    let houseName: String?
    let layout: LayoutKeys?
    let bones: Int?
    let freeUsed: Int?
}

/// Counts the keys of a JSON object without knowing its values —
/// the room-item count for My Ghar.
struct LayoutKeys: Decodable {
    let count: Int
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)
        count = container.allKeys.count
    }
    struct AnyCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { self.intValue = intValue; self.stringValue = "\(intValue)" }
    }
}

struct OverviewGames: Decodable {
    let daily: [String: OverviewGameDay]?
    let best: [String: Int]?
    let bestByDiff: [String: [String: Int]]?
}

struct OverviewGameDay: Decodable {
    let day: String?
    let paid: Int?
    let xpToday: Int?
}

struct OverviewIdentity: Decodable {
    let groupCode: String?
    let nickname: String?
    let groupName: String?
}

struct OverviewMyName: Decodable {
    let english: String?
    let devanagari: String?
}

/// A wrapping chip layout for the dashboard's name lists — chips
/// flow left to right and wrap to the next line, like the web's
/// done-chips. Uses the iOS 16 Layout protocol, so it measures
/// itself correctly (no GeometryReader height guessing).
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                y += rowHeight + lineSpacing
                x = 0
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                y += rowHeight + lineSpacing
                x = bounds.minX
                rowHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
    }
}

private struct ChipFlow: View {
    let items: [String]
    var body: some View {
        FlowLayout {
            ForEach(items, id: \.self) { item in
                Text(item)
                    .font(.subheadline)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color(.systemGray5))
                    .clipShape(Capsule())
            }
        }
    }
}
