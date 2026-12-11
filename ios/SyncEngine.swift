import Foundation

/// SyncEngine — Phase 4 (1.1).
///
/// One parent account, one progress record. The server holds the true
/// record; the app keeps a local copy and syncs it up and down.
///
/// Merge rules (Phase 1 spec, approved 2026-12-02):
/// - Lifetime XP max-merges; the spendable balance NEVER drops.
/// - Heard words union (server caps 200 per deck).
/// - Missions: verified outranks done.
/// - Streak: the row with the latest last_day wins (America/New_York);
///   on a tie the higher count wins.
/// - Bones track lifetime XP 1:1; shop ownership unions.
/// - First sync pushes XP in chunks of at most 1,000 per call (the
///   server rejects a bigger single gain). The server also clamps each
///   day's gain to the 2,000 XP daily cap and returns the XP it actually
///   accepted — the engine honours that and retries the rest on the
///   next sync, so progress is never lost.
/// - The app's balance (ghar.xp.total) is the SPENDABLE balance, not
///   lifetime. Lifetime is reconstructed as balance + spent, where spent
///   comes from persisted inputs only: owned decorations (minus the
///   first 3 free), Suga fed x5, Suga taught x10, owned upgrades at
///   full price, Suga renames x25 and mimics x20 (Gemini audit #4 —
///   the last three used to be forgiven, so the next sync refunded
///   them; they are now spent through /spend AND reconstructed).
///
/// Deliberately NOT synced in v1 (no safe shared schema yet):
/// - Room layout (ghar.layout) and stored decorations (ghar.shop.stored):
///   the website room and the app room render different coordinate
///   systems; syncing raw layout JSON could scramble the room.
/// - Mystery-box treasures DO sync now (Gemini audit follow-up): the
///   merge pulls /mystery into the owned set and pushes local
///   mystery-pool items to /mystery. They are NOT pushed to /shop —
///   they are prizes, not purchases, and the web dashboard lists
///   them under "Mystery treasures earned", not "Shop items owned".
///   (Before this, the app never pulled /mystery, so web-earned
///   treasures never showed on iOS, and app-earned treasures landed
///   in /shop, showing as shop items on the web.)
/// - Games daily counters / quiz stats: the SOLO-game caps for Chess,
///   Memory and Scramble DO sync now (audit #7 — SoloGameRewards
///   pushes on award, merge() seeds from the server). Balloon Pop,
///   Bagh-Chal and Fetch keep their own caps in their views and do
///   not sync yet; quiz stats (best streak + total correct) DO sync
///   now (Gemini audit #3 — merge() pulls/pushes /quiz-stats).
///   The teen mystery-box claim (ghar.teenmystery.claimed) and the
///   upgrades set (ghar.upgrades.owned) still don't sync as sets —
///   their XP is captured (spend + reconstructedSpent), but the
///   claim/ownership itself is per-device for now.
/// (Leaderboard identity IS synced — server wins when set, else the
///  local identity for this child is pushed up. The report/block UI
///  lives in LeaderboardView, Phase 4.)
@MainActor
final class SyncEngine: ObservableObject {
    static let shared = SyncEngine()

    // MARK: - Published state

    @Published private(set) var isSyncing = false
    /// The last sync failure, if any. Nil when the last sync succeeded.
    @Published private(set) var lastError: String?

    // MARK: - Constants

    private static let dailyXPCap = 2_000
    private static let maxXPPerCall = 1_000
    private static let heardCapPerDeck = 200

    /// Unified shop prices (Phase 1 spec: the app's ladder, 32 items,
    /// 1,853 XP for everything). Used only to reconstruct what the
    /// child has already spent, from the owned set.
    ///
    /// Suga has TWO ids: the app's shop id is "buddy" (the room,
    /// the feed/teach guards and the DecoSet all use it) while the
    /// server + website use "suga". Both price at 140 here so the
    /// first-sign-in reconstruction is right whichever side bought
    /// him (audit R5); the merge normalises "suga" to "buddy" and
    /// the push back maps "buddy" to "suga".
    private static let shopPrices: [String: Int] = [
        // 14 shared items (app ladder)
        "suga": 140, "buddy": 140, "tulsi": 15, "mandir": 175, "ghanta": 125,
        "rangoli": 45, "diyo": 5, "jamara": 30, "sayapatri": 20,
        "changa": 85, "mala": 55, "door": 20, "windows": 10,
        "flags": 35, "himal": 105,
        // 18 web-only items (ported to the app in Phase 3)
        "mainbatti": 15, "football": 20, "chiya": 25, "tasbir": 30,
        "phool": 30, "khelauna": 35, "ghadi": 40, "kursi": 45,
        "laltin": 45, "radio": 50, "kitab": 55, "mayur": 65,
        "madal": 70, "hatti": 80, "garden": 83, "chautari": 90,
        "sofa": 90, "bed": 120,
    ]

    /// Free tier: the first 3 decorations are free. The owned set does
    /// not record order, so the reconstruction drops the 3 most
    /// expensive owned items — the child-favourable reading, so the
    /// merge can never take XP away.
    private static let freeDecorationCount = 3
    private static let sugaFeedCost = 5
    private static let sugaTeachCost = 10
    private static let sugaRenameCost = 25
    private static let sugaMimicCost = 20

    /// Mystery-box treasure ids (the 6-item pool — same as
    /// mysteryBoxPrizes in ContentView and MYSTERY in the website's
    /// shop-data.js). Prizes, never for sale: they live in /mystery
    /// on the server, not /shop (Gemini audit follow-up).
    private static let mysteryTreasureIds: Set<String> = [
        "guleyli", "nanglo", "charkha", "khukuri", "sarangi", "karuwa",
    ]

    private let defaults = UserDefaults.standard
    private var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    private init() {}

    // MARK: - Server models
    // NOTE: the server returns JSON null for fields never set on the website
    // (streak daily dates, Suga fed date/name, dog/house name, My Name).
    // Those are optional here so a null never fails the whole merge.

    private struct ServerProgress: Decodable {
        let childId: String
        let name: String
        let xp: Int?
        let xpSpent: Int
        let spendable: Int
        let quizFreeUsed: Int?
        // Unix timestamp (REAL column, time.time()) — NOT a string.
        // Decoding it as String? is what broke the whole merge.
        let certEarnedAt: Double?
        let heard: [String: [String]]
    }

    private struct ServerStreak: Decodable {
        let count: Int?
        let lastDay: String?
        let dailyDone: String?
        let dailyQuizDate: String?
        let dailyQuizCount: Int?
    }

    private struct ServerWriting: Decodable {
        let traced: [String]
        let done: [String]
        let tracexp: [String]
        let boxesGranted: [String]
        let boxes: Int?
    }

    private struct ServerSuga: Decodable {
        let taught: [String]
        let fedDate: String?
        let fedCount: Int?
        let name: String?
    }

    private struct ServerMyGhar: Decodable {
        let dogName: String?
        let houseName: String?
        let layout: [String: JSONValue]
        let bones: Int
        let freeUsed: Int
        let setBonusesJson: String
        let levelClaimedJson: String
        let storedJson: String
    }

    /// Minimal JSON value so the room layout decodes without a schema.
    private enum JSONValue: Decodable {
        case string(String), number(Double), bool(Bool), null
        case array([JSONValue]), object([String: JSONValue])

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { self = .null; return }
            if let v = try? c.decode(Bool.self) { self = .bool(v); return }
            if let v = try? c.decode(Double.self) { self = .number(v); return }
            if let v = try? c.decode(String.self) { self = .string(v); return }
            if let v = try? c.decode([JSONValue].self) { self = .array(v); return }
            if let v = try? c.decode([String: JSONValue].self) { self = .object(v); return }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unknown JSON value")
        }
    }

    private struct ServerMyName: Decodable {
        let english: String?
        let devanagari: String?
    }

    private struct ServerLeaderboardIdentity: Decodable {
        let groupCode: String?
        let nickname: String?
        let groupName: String?
    }

    /// Danfe map (Phase 5.4): places found + whether the Explorer
    /// badge was granted. `found` is a plain list of place ids.
    private struct ServerMap: Decodable {
        var found: [String] = []
        var explorerAwarded: Bool = false
    }

    /// One game's daily cap + bests, as GET /children/{id}/games
    /// returns them (audit #7). `daily` is keyed by game; each entry
    /// carries the day the cap was recorded under.
    private struct ServerGames: Decodable {
        struct Daily: Decodable {
            var day: String?
            var paid: Int?
            var xpToday: Int?
        }
        var daily: [String: Daily]?
    }

    /// Quiz stats, as GET /children/{id}/quiz-stats returns them
    /// (Gemini audit #3): best streak + total correct answers.
    /// The server max-merges both on POST, so a stale device can
    /// never lower them.
    private struct ServerQuizStats: Decodable {
        var streakBest: Int?
        var correctTotal: Int?
    }

    private struct ServerShakyWords: Decodable {
        struct Entry: Decodable {
            let wordId: String
            let misses: Int
            let updatedAt: Double
        }
        var missed: [String: Int]?
        var entries: [Entry]?
    }

    private struct ProgressAccept: Decodable {
        let ok: Bool
        let xp: Int
    }

    private struct SpendAccept: Decodable {
        let ok: Bool
        let spendable: Int
    }

    // MARK: - Local state accessors

    private var localSpendable: Int {
        get { defaults.integer(forKey: "ghar.xp.total") }
        set { defaults.set(newValue, forKey: "ghar.xp.total") }
    }

    private var localQuizFreeUsed: Int {
        get { defaults.integer(forKey: "ghar.quiz.freeUsed") }
        set { defaults.set(newValue, forKey: "ghar.quiz.freeUsed") }
    }

    private func localStringSet(_ key: String) -> Set<String> {
        guard let data = defaults.data(forKey: key),
              let set = try? JSONDecoder().decode(Set<String>.self, from: data)
        else { return [] }
        return set
    }

    private func saveStringSet(_ set: Set<String>, key: String) {
        if let data = try? JSONEncoder().encode(set) {
            defaults.set(data, forKey: key)
        }
    }

    /// Comma-separated word ids (ghar.writing.traced / .done are Strings).
    private func localCSVSet(_ key: String) -> Set<String> {
        let raw = defaults.string(forKey: key) ?? ""
        return Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    private func saveCSVSet(_ set: Set<String>, key: String) {
        defaults.set(set.sorted().joined(separator: ","), forKey: key)
    }

    /// What the child has already spent, reconstructed from persisted
    /// inputs only (Phase 1 spec). Never overstates: unknown items count
    /// as free. The free 3 are the FIRST 3 in acquisition order
    /// (Gemini audit #8), matching the website — the old "3 dearest"
    /// heuristic disagreed with the website's purchase-order math.
    /// Items in the owned set but not in the order array are
    /// locally-granted prizes (free), so they never add to the total.
    /// Upgrades are never free (big-ticket, full price) and are
    /// reconstructed from the owned upgrade set; renames and mimics
    /// are counted from their counters (Gemini audit #4).
    private var reconstructedSpent: Int {
        let owned = localStringSet("ghar.shop.owned").union(localStringSet("ghar.shop.stored"))
        let order = (try? JSONDecoder().decode([String].self,
            from: defaults.data(forKey: "ghar.shop.order") ?? Data())) ?? []
        let ordered = order.filter { Self.shopPrices[$0] != nil && owned.contains($0) }
        let paidOrdered = ordered.dropFirst(Self.freeDecorationCount)
        let shopSpent = paidOrdered.map { Self.shopPrices[$0] ?? 0 }.reduce(0, +)
        let fed = defaults.integer(forKey: "ghar.buddy.fed")
        let taught = localStringSet("ghar.buddy.taught").count
        let upgrades = localStringSet("ghar.upgrades.owned")
            .map { Self.shopPrices[$0] ?? 0 }.reduce(0, +)
        let renames = defaults.integer(forKey: "ghar.buddy.renameCount")
        let mimics = defaults.integer(forKey: "ghar.buddy.mimicCount")
        return shopSpent + fed * Self.sugaFeedCost + taught * Self.sugaTeachCost
            + upgrades + renames * Self.sugaRenameCost + mimics * Self.sugaMimicCost
    }

    private var localLifetime: Int { localSpendable + reconstructedSpent }

    /// True when `newerDay` is exactly 1 Gregorian calendar day after `olderDay`.
    private static func isNextCalendarDay(from olderDay: String, to newerDay: String) -> Bool {
        guard olderDay.count == 10, newerDay.count == 10 else { return false }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd"
        guard let d1 = f.date(from: olderDay), let d2 = f.date(from: newerDay) else { return false }
        return Calendar(identifier: .gregorian).dateComponents([.day], from: d1, to: d2).day == 1
    }

    /// Eastern (America/New_York) calendar day, yyyy-MM-dd — the same
    /// day the server uses for streaks and the daily cap.
    private static func easternToday() -> String {
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "America/New_York")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    /// Word id -> deck id, from the bundled pack (the same file GharAPI
    /// reads). The server stores heard words per deck; the app stores
    /// one flat set, so the map is needed to push per deck.
    private var cachedWordDeckMap: [String: String]?

    private func wordDeckMap() -> [String: String] {
        if let cached = cachedWordDeckMap { return cached }
        // BundleContent.sh copies nepal-v1.json to Content/packs/nepal-v1
        // with NO extension (mirroring /packs/nepal-v1). Try nil first,
        // falling back to .json in case a dev bundle includes the extension.
        let url = Bundle.main.url(forResource: "nepal-v1", withExtension: nil, subdirectory: "Content/packs")
            ?? Bundle.main.url(forResource: "nepal-v1", withExtension: "json", subdirectory: "Content/packs")
        guard let url,
              let data = try? Data(contentsOf: url),
              let pack = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let decks = pack["decks"] as? [[String: Any]] else { return [:] }
        var map: [String: String] = [:]
        for deck in decks {
            guard let deckId = deck["id"] as? String,
                  let words = deck["words"] as? [[String: Any]] else { continue }
            for word in words {
                if let wordId = word["id"] as? String { map[wordId] = deckId }
            }
        }
        cachedWordDeckMap = map
        return map
    }

    // MARK: - Transport

    private func get<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
        let data = try await AuthService.shared.authorizedData(path: path, method: "GET", jsonBody: nil)
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw AuthError.server("Couldn't read \(path): \(error.localizedDescription)")
        }
    }

    private func getDict(_ path: String) async throws -> [String: String] {
        let data = try await AuthService.shared.authorizedData(path: path, method: "GET", jsonBody: nil)
        do {
            return try decoder.decode([String: String].self, from: data)
        } catch {
            throw AuthError.server("Couldn't read \(path): \(error.localizedDescription)")
        }
    }

    private func getStringList(_ path: String) async throws -> [String] {
        let data = try await AuthService.shared.authorizedData(path: path, method: "GET", jsonBody: nil)
        let obj: [String: [String]]
        do {
            obj = try decoder.decode([String: [String]].self, from: data)
        } catch {
            throw AuthError.server("Couldn't read \(path): \(error.localizedDescription)")
        }
        if let items = obj["items"] { return items }
        if let rewarded = obj["rewarded"] { return rewarded }
        if let found = obj["found"] { return found }
        return []
    }

    private func post(_ path: String, body: [String: Any]) async throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: body)
        return try await AuthService.shared.authorizedData(path: path, method: "POST", jsonBody: data)
    }

    private func postOK(_ path: String, body: [String: Any]) async throws {
        _ = try await post(path, body: body)
    }

    private struct PendingSpend: Codable {
        let childId: String
        let amount: Int
        let reason: String
        let key: String
    }

    private static let pendingSpendsKey = "ghar.sync.pendingSpends"

    private func loadPendingSpends() -> [PendingSpend] {
        guard let data = defaults.data(forKey: Self.pendingSpendsKey),
              let items = try? JSONDecoder().decode([PendingSpend].self, from: data) else { return [] }
        return items
    }

    private func savePendingSpends(_ items: [PendingSpend]) {
        if items.isEmpty {
            defaults.removeObject(forKey: Self.pendingSpendsKey)
        } else if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: Self.pendingSpendsKey)
        }
    }

    private func flushPendingSpends(for childId: String) async {
        var queue = loadPendingSpends()
        guard queue.contains(where: { $0.childId == childId }) else { return }
        var remaining: [PendingSpend] = []
        for item in queue {
            guard item.childId == childId else {
                remaining.append(item)
                continue
            }
            do {
                let data = try await post("/accounts/children/\(item.childId)/spend", body: [
                    "amount": item.amount, "reason": item.reason, "key": item.key,
                ])
                _ = try decoder.decode(SpendAccept.self, from: data)
            } catch {
                remaining.append(item)
            }
        }
        queue = remaining
        savePendingSpends(queue)
    }

    /// Record a spend at purchase time (audit R1). Uses a durable outbox
    /// so offline/failed spends flush to `/spend` before pulling `/progress`
    /// on the next sync (preventing silent refunds).
    func spend(amount: Int, reason: String) async {
        guard amount > 0 else { return }
        guard AuthService.shared.isSignedIn else { return }
        guard let childId = defaults.string(forKey: "ghar.account.childId"),
              !childId.isEmpty else { return }
        let key = "spend-\(childId)-\(UUID().uuidString)"
        do {
            let data = try await post("/accounts/children/\(childId)/spend", body: [
                "amount": amount, "reason": reason, "key": key,
            ])
            _ = try decoder.decode(SpendAccept.self, from: data)
        } catch {
            var queue = loadPendingSpends()
            queue.append(PendingSpend(childId: childId, amount: amount, reason: reason, key: key))
            savePendingSpends(queue)
        }
    }

    /// Push one solo game's daily cap to the server (audit #7). The
    /// server max-merges on the same day, so re-pushing is harmless.
    /// No-op when not signed in. Errors are swallowed by the caller —
    /// the local cap stands, and the next sync re-pushes.
    func pushGameCap(game: String, paid: Int, xpToday: Int, day: String) async {
        guard AuthService.shared.isSignedIn else { return }
        guard let childId = defaults.string(forKey: "ghar.account.childId"),
              !childId.isEmpty else { return }
        do {
            try await postOK("/accounts/children/\(childId)/games", body: [
                "game": game, "day": day, "paid": max(paid, 0), "xp_today": max(xpToday, 0),
            ])
        } catch {
            // Fire-and-forget: the local cap stands, and the next
            // sync re-pushes. Never surface a cap-push failure.
        }
    }

    // MARK: - Entry points

    /// Serializes all sync & learner-switch operations in FIFO order so
    /// a background/launch sync can never race with `switchToChild` and
    /// write Child A's merged state under Child B's active `childId`.
    private var operationChain: Task<Void, Never>?

    private func enqueue(_ work: @escaping @MainActor () async -> Void) async {
        let previous = operationChain
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        operationChain = task
        await task.value
    }

    /// First sign-in merge for one child. Pulls the server record,
    /// max-merges it with the local record (nothing decreases), writes
    /// the merged values locally, then pushes them back up. Runs once
    /// per child; later syncs are incremental.
    func mergeOnSignIn(childId: String) async {
        await enqueue { [self] in
            await performMergeOnSignIn(childId: childId)
        }
    }

    private func performMergeOnSignIn(childId: String) async {
        guard AuthService.shared.isSignedIn else { return }
        guard !defaults.bool(forKey: "ghar.sync.merged.\(childId)") else {
            await performSyncNow(childId: childId)
            return
        }
        isSyncing = true
        defer { isSyncing = false }
        do {
            try await merge(childId: childId)
            defaults.set(true, forKey: "ghar.sync.merged.\(childId)")
            defaults.set(childId, forKey: "ghar.sync.mergedChildId")
            lastError = nil
        } catch {
            lastError = (error as? AuthError)?.message ?? error.localizedDescription
        }
    }

    /// Switch the device to a different learner. Syncs the outgoing
    /// learner out first (best effort, so nothing they earned in this
    /// session is lost), wipes the local progress keys, then runs the
    /// first-sign-in merge for the incoming learner.
    func switchToChild(childId: String, name: String) async {
        await enqueue { [self] in
            let current = defaults.string(forKey: "ghar.account.childId") ?? ""
            if current != childId && !current.isEmpty {
                await performSyncNow(childId: current)
                wipeLocalProgress()
            }
            defaults.set(childId, forKey: "ghar.account.childId")
            defaults.set(name, forKey: "ghar.account.childName")
            if current != childId {
                restoreHouseHuntIfNeeded(childId: childId)
            }
            await performMergeOnSignIn(childId: childId)
        }
    }

    /// Wipe this device's progress. Every "ghar." key goes, EXCEPT the
    /// Premium flag — the $7.99 unlock belongs to the Apple ID, not
    /// the account, and the app re-derives it from StoreKit
    /// entitlements on the next launch — and EXCEPT the push-reminder
    /// keys. Those belong to the parent (one token, one opt-in per
    /// device), not to a learner, so a learner switch must not wipe
    /// them — wiping would flip the dashboard toggle OFF on the next
    /// launch while the token stays registered on the server. Sign-out
    /// clears them separately via PushManager.resetForSignOut().
    /// Used on learner switch and sign-out (the server holds the
    /// progress, so it comes back).
    private static let preservedDeviceKeys: Set<String> = [
        "ghar.premium.unlocked",
        "ghar.welcome.played",
        "ghar.myghar.toured",
        "ghar.lessonTour.done",
        "ghar.digestExplicit",
        // The one-time celebratory paywall is a device memory, not a
        // learner's: wiping it re-popped the paywall on every switch
        // to a kid who had already finished the free tier.
        "ghar.paywall.celebrated",
        "ghar.sync.pendingSpends",
        "ghar.househunt.parentApproved",
        "ghar.househunt.freeScansDate",
        "ghar.househunt.freeScansUsed",
    ]

    // House Hunt progress is local-only, but it belongs to a CHILD,
    // not to the device. The active keys are archived under the
    // outgoing child's id before a wipe and restored when that child
    // comes back — a sibling (or another parent after sign-out) must
    // never inherit the trophy/Wordbook, and pack-specific found sets
    // must not be lost either. Parent approval and the daily free-scan
    // allowance stay device-level above.
    private static let houseHuntArchivePrefix = "ghar.househunt.archive."

    private static func isActiveHouseHuntKey(_ key: String) -> Bool {
        key == "ghar.househunt.found"
            || key.hasPrefix("ghar.househunt.found.")
            || key == "ghar.househunt.discovered"
            || key == "ghar.househunt.completedCount"
            || key == "ghar.househunt.trophyUnlocked"
            || key == "ghar.househunt.randomTargets"
    }

    private var activeHouseHuntKeys: [String] {
        defaults.dictionaryRepresentation().keys
            .filter { Self.isActiveHouseHuntKey($0) }
            .sorted()
    }

    private func archiveHouseHunt(childId: String) {
        guard !childId.isEmpty else { return }
        let values = Dictionary(uniqueKeysWithValues: activeHouseHuntKeys.compactMap { key in
            defaults.object(forKey: key).map { (key, $0) }
        })
        let archiveKey = Self.houseHuntArchivePrefix + childId
        if values.isEmpty {
            defaults.removeObject(forKey: archiveKey)
        } else {
            defaults.set(values, forKey: archiveKey)
        }
    }

    private func restoreHouseHuntIfNeeded(childId: String) {
        // Local-only progress present before a first sign-in is adopted
        // by the incoming learner, exactly like the rest of the merge.
        // Only an empty active slot takes that child's archive.
        guard activeHouseHuntKeys.isEmpty,
              let values = defaults.dictionary(forKey: Self.houseHuntArchivePrefix + childId)
        else { return }
        for (key, value) in values where Self.isActiveHouseHuntKey(key) {
            defaults.set(value, forKey: key)
        }
    }

    func forgetHouseHunt(childId: String) {
        guard !childId.isEmpty else { return }
        defaults.removeObject(forKey: Self.houseHuntArchivePrefix + childId)
    }

    func forgetAllHouseHuntArchives() {
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(Self.houseHuntArchivePrefix) {
            defaults.removeObject(forKey: key)
        }
    }

    func wipeLocalProgress(preservingHouseHunt: Bool = true) {
        let current = defaults.string(forKey: "ghar.account.childId") ?? ""
        if preservingHouseHunt {
            archiveHouseHunt(childId: current)
        } else {
            forgetHouseHunt(childId: current)
        }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("ghar.") {
            if !Self.preservedDeviceKeys.contains(key)
                && !key.hasPrefix("ghar.push.")
                && !key.hasPrefix(Self.houseHuntArchivePrefix) {
                defaults.removeObject(forKey: key)
            }
        }
        DispatchQueue.main.async {
            DeckProgress.resetSessionState()
            WidgetSharedStore.syncFromApp()
        }
    }

    /// Incremental sync for the active child: pull, max-merge locally,
    /// push the diffs. Safe to call often; a failed run keeps the local
    /// copy and retries next time.
    func syncNow(childId: String? = nil) async {
        await enqueue { [self] in
            await performSyncNow(childId: childId)
        }
    }

    private func performSyncNow(childId: String? = nil) async {
        guard AuthService.shared.isSignedIn else { return }
        let id = childId ?? defaults.string(forKey: "ghar.account.childId") ?? ""
        guard !id.isEmpty else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            try await merge(childId: id)
            lastError = nil
        } catch {
            lastError = (error as? AuthError)?.message ?? error.localizedDescription
        }
    }

    // MARK: - Merge

    /// Pull the server record, max-merge with the local record, write
    /// the merged values locally, then push them back up. Throws on a
    /// pull failure (nothing is written); push failures are swallowed
    /// per-domain so one bad call cannot block the rest.
    private func merge(childId: String) async throws {
        // Flush any queued offline spends before pulling /progress so
        // the server's spendable balance reflects them first.
        await flushPendingSpends(for: childId)
        // --- Pull in parallel via async let (5-10x faster than sequential GETs;
        // all-or-nothing for required domains, best-effort for optional domains) ---
        async let pProgress: ServerProgress = get("/accounts/children/\(childId)/progress", as: ServerProgress.self)
        async let pMissions: [String: String] = getDict("/accounts/children/\(childId)/missions")
        async let pShop: [String] = getStringList("/accounts/children/\(childId)/shop")
        async let pStreak: ServerStreak = get("/accounts/children/\(childId)/streak", as: ServerStreak.self)
        async let pWriting: ServerWriting = get("/accounts/children/\(childId)/writing", as: ServerWriting.self)
        async let pSuga: ServerSuga = get("/accounts/children/\(childId)/suga", as: ServerSuga.self)
        async let pMyGhar: ServerMyGhar = get("/accounts/children/\(childId)/myghar", as: ServerMyGhar.self)
        async let pMyName: ServerMyName = get("/accounts/children/\(childId)/myname", as: ServerMyName.self)
        async let pRewards: [String] = getStringList("/accounts/children/\(childId)/deck-rewards")
        async let pIdentity: ServerLeaderboardIdentity = get("/accounts/children/\(childId)/leaderboard-identity", as: ServerLeaderboardIdentity.self)
        async let pMap: ServerMap = get("/accounts/children/\(childId)/map", as: ServerMap.self)
        async let pGames: ServerGames? = try? await get("/accounts/children/\(childId)/games", as: ServerGames.self)
        async let pQuizStats: ServerQuizStats? = try? await get("/accounts/children/\(childId)/quiz-stats", as: ServerQuizStats.self)
        async let pMystery: [String]? = try? await getStringList("/accounts/children/\(childId)/mystery")
        async let pShaky: ServerShakyWords? = try? await get("/accounts/children/\(childId)/shaky-words", as: ServerShakyWords.self)

        let serverProgress = try await pProgress
        let serverMissions = try await pMissions
        let serverShop = try await pShop
        let serverStreak = try await pStreak
        let serverWriting = try await pWriting
        let serverSuga = try await pSuga
        let serverMyGhar = try await pMyGhar
        let serverMyName = try await pMyName
        let serverRewards = try await pRewards
        let serverIdentity = try await pIdentity
        let serverMap = try await pMap
        let serverGames = await pGames
        let serverQuizStats = await pQuizStats
        let serverMystery = await pMystery ?? []
        let serverShaky = await pShaky

        // --- Merge: XP (the heart of it) ---
        let localSpent = reconstructedSpent
        let serverSpent = serverProgress.xpSpent ?? 0
        let mergedLifetime = max(localLifetime, serverProgress.xp ?? 0)
        // Reconcile cross-device spends: if another device/web spent more XP
        // than local has reconstructed, deduct the server's spent amount from
        // mergedLifetime instead of taking max(localSpendable, serverSpendable)
        // (which inflated lifetime XP on the next sync).
        let mergedSpendable: Int
        if serverSpent > localSpent {
            mergedSpendable = max(0, mergedLifetime - serverSpent)
        } else {
            mergedSpendable = max(localSpendable, serverProgress.spendable)
        }
        let mergedQuiz = max(localQuizFreeUsed, serverProgress.quizFreeUsed ?? 0)
        // The server's spent, after the lifetime push lands, must be
        // lifetime - spendable. It is raised with a /spend call below.
        let targetSpent = max(mergedLifetime - mergedSpendable, 0)

        // --- Merge: heard (flat local set <-> per-deck server dict) ---
        var mergedHeard = localStringSet("ghar.heard.words")
        for words in serverProgress.heard.values { mergedHeard.formUnion(words) }

        // --- Merge: missions (verified outranks done) ---
        var mergedMissions = serverMissions
        for id in localStringSet("ghar.missions.verified") { mergedMissions[id] = "verified" }
        for id in localStringSet("ghar.missions.completed") where mergedMissions[id] == nil {
            mergedMissions[id] = "done"
        }

        // --- Merge: shop ---
        // Suga's id is "suga" on the server/website but "buddy" in
        // the app (audit R5). Normalise the server side to the app
        // side here, so a website-bought Suga shows in the app room
        // and is not re-buyable; the push-back below maps it back.
        let localStored = localStringSet("ghar.shop.stored")
        var mergedShop = Set(serverShop.map { $0 == "suga" ? "buddy" : $0 })
        mergedShop.formUnion(localStringSet("ghar.shop.owned"))
        mergedShop.formUnion(localStored)
        // Mystery-box treasures from the web's /mystery land in the owned
        // set too, so a treasure earned in a web Mystery Box shows in
        // the app room (Gemini audit follow-up — the app never pulled
        // /mystery before). The ids are the same on both sides.
        mergedShop.formUnion(serverMystery)
        // Backfill the acquisition order from the server's /shop
        // order (Gemini audit #8): ONLY real shop catalog items join
        // `shopOrder` — non-shop prizes (dog, quiz50, etc.) and mystery
        // treasures must never consume a first-3-free slot.
        var shopOrder = ((try? JSONDecoder().decode([String].self,
            from: defaults.data(forKey: "ghar.shop.order") ?? Data())) ?? [])
            .filter { Self.shopPrices[$0] != nil }
        for serverId in serverShop {
            let appId = serverId == "suga" ? "buddy" : serverId
            guard Self.shopPrices[appId] != nil else { continue }
            if !shopOrder.contains(appId) { shopOrder.append(appId) }
        }

        // --- Merge: streak (merge count/lastDay, dailyDone, and dailyQuiz independently) ---
        let localStreak = (
            count: defaults.integer(forKey: "ghar.streak.count"),
            lastDay: defaults.string(forKey: "ghar.streak.lastDay") ?? "",
            dailyDone: defaults.string(forKey: "ghar.daily.done") ?? "",
            dailyQuizDate: defaults.string(forKey: "ghar.daily.quizDate") ?? "",
            dailyQuizCount: defaults.integer(forKey: "ghar.daily.quizCount")
        )
        let serverLastDay = serverStreak.lastDay ?? ""
        let serverCount = serverStreak.count ?? 0
        // Consecutive-day merge: if one device recorded TODAY (e.g. count=1)
        // before pulling YESTERDAY's streak (e.g. count=2) from the server,
        // continue the streak to max(newer, older + 1) instead of wiping it to 1!
        let mergedStreakCount: Int
        let mergedStreakLastDay: String
        if serverLastDay > localStreak.lastDay {
            mergedStreakLastDay = serverLastDay
            if Self.isNextCalendarDay(from: localStreak.lastDay, to: serverLastDay), localStreak.count > 0 {
                mergedStreakCount = max(serverCount, localStreak.count + 1)
            } else {
                mergedStreakCount = serverCount
            }
        } else if localStreak.lastDay > serverLastDay {
            mergedStreakLastDay = localStreak.lastDay
            if Self.isNextCalendarDay(from: serverLastDay, to: localStreak.lastDay), serverCount > 0 {
                mergedStreakCount = max(localStreak.count, serverCount + 1)
            } else {
                mergedStreakCount = localStreak.count
            }
        } else {
            mergedStreakLastDay = localStreak.lastDay
            mergedStreakCount = max(localStreak.count, serverCount)
        }
        let serverWinsStreak = (mergedStreakLastDay == serverLastDay && mergedStreakCount == serverCount)
        let mergedDailyDone = max(localStreak.dailyDone, serverStreak.dailyDone ?? "")
        let serverQuizDate = serverStreak.dailyQuizDate ?? ""
        let serverQuizCount = serverStreak.dailyQuizCount ?? 0
        let mergedQuizDate: String
        let mergedQuizCount: Int
        if serverQuizDate > localStreak.dailyQuizDate {
            mergedQuizDate = serverQuizDate
            mergedQuizCount = serverQuizCount
        } else if serverQuizDate == localStreak.dailyQuizDate {
            mergedQuizDate = localStreak.dailyQuizDate
            mergedQuizCount = max(localStreak.dailyQuizCount, serverQuizCount)
        } else {
            mergedQuizDate = localStreak.dailyQuizDate
            mergedQuizCount = localStreak.dailyQuizCount
        }
        let mergedStreak = (
            count: mergedStreakCount,
            lastDay: mergedStreakLastDay,
            dailyDone: mergedDailyDone,
            dailyQuizDate: mergedQuizDate,
            dailyQuizCount: mergedQuizCount
        )

        // --- Merge: writing (done outranks traced) ---
        var mergedDone = Set(serverWriting.done)
        mergedDone.formUnion(localCSVSet("ghar.writing.done"))
        var mergedTraced = Set(serverWriting.traced)
        mergedTraced.formUnion(localCSVSet("ghar.writing.traced"))
        mergedTraced.subtract(mergedDone)
        let mergedTraceXP = Set(serverWriting.tracexp).union(mergedTraced).union(mergedDone)
        // Mystery-box claim flags: union server boxes_granted with local
        // ghar.giftbox.opened so claimed boxes persist across devices/switches.
        var mergedGiftBoxes = Set(serverWriting.boxesGranted)
        mergedGiftBoxes.formUnion(localStringSet("ghar.giftbox.opened"))

        // --- Merge: Suga ---
        var mergedTaught = Set(serverSuga.taught)
        mergedTaught.formUnion(localStringSet("ghar.buddy.taught"))
        let mergedFedCount = max(serverSuga.fedCount ?? 0, defaults.integer(forKey: "ghar.buddy.fed"))
        // Fed date: the latest of the local stamp (set by feedBuddy)
        // and the server's — a feeding from the app advances the
        // server's date, so the website's fed_count logic (which only
        // counts feedings with a newer fed_date) sees app feedings
        // too (Gemini audit #6). yyyy-MM-dd compares chronologically.
        let localFedDate = defaults.string(forKey: "ghar.buddy.fedDate") ?? ""
        let mergedFedDate = max(localFedDate, serverSuga.fedDate ?? "")
        // Name: the local name wins when the child renamed him on the
        // app; otherwise the server's name (set on the website) wins.
        let localBuddyName = defaults.string(forKey: "ghar.buddy.name") ?? ""
        let mergedBuddyName = localBuddyName.isEmpty ? (serverSuga.name ?? "") : localBuddyName

        // --- Merge: My Ghar ---
        // Preserve bonus bones (e.g. House Hunt 10/10 +20 bones) alongside lifetime XP.
        let localBones = defaults.integer(forKey: "ghar.dog.bones")
        let mergedBones = max(mergedLifetime, localBones, serverMyGhar.bones)
        // Free decorations (R6): only the purchasable items count toward
        // the 3 free — mystery treasures, cost-0 exclusives and teen
        // prizes are owned but never bought, so they must not burn a
        // free slot on the web.
        let purchasableOwned = localStringSet("ghar.shop.owned")
            .intersection(Set(Self.shopPrices.keys))
            .subtracting(Self.mysteryTreasureIds)
        let localFreeUsed = min(purchasableOwned.count, Self.freeDecorationCount)
        let mergedFreeUsed = max(serverMyGhar.freeUsed, localFreeUsed)
        var mergedSetBonuses = Set((try? JSONDecoder().decode([String].self,
            from: Data((serverMyGhar.setBonusesJson).utf8))) ?? [])
        mergedSetBonuses.formUnion(localStringSet("ghar.sets.awarded"))
        // Normalise the old website id "sky-temple" to the app's "sky"
        // (Gemini audit #5) so a set completed on the website before
        // the id fix still counts as awarded here, and the +100 XP
        // bonus is never paid twice.
        if mergedSetBonuses.contains("sky-temple") {
            mergedSetBonuses.remove("sky-temple")
            mergedSetBonuses.insert("sky")
        }
        let mergedLevel = max(Int(serverMyGhar.levelClaimedJson) ?? 0,
                              defaults.integer(forKey: "ghar.dog.stage"))
        // Dog name: the app's default is "Bhunte" — a local "Bhunte"
        // means never renamed, so the server's name wins; anything else
        // is a real rename and wins.
        let localDogName = defaults.string(forKey: "ghar.dog.name") ?? "Bhunte"
        let mergedDogName = localDogName == "Bhunte" && !(serverMyGhar.dogName ?? "").isEmpty
            ? (serverMyGhar.dogName ?? "") : localDogName
        let localHouseName = defaults.string(forKey: "ghar.house.name") ?? ""
        let mergedHouseName = localHouseName.isEmpty ? (serverMyGhar.houseName ?? "") : localHouseName

        // --- Merge: My Name (local wins when set, else the server's) ---
        let localNameEN = defaults.string(forKey: "ghar.myname.english") ?? ""
        let localNameNE = defaults.string(forKey: "ghar.myname.devanagari") ?? ""
        let mergedNameEN = localNameEN.isEmpty ? (serverMyName.english ?? "") : localNameEN
        let mergedNameNE = localNameNE.isEmpty ? (serverMyName.devanagari ?? "") : localNameNE

        // --- Merge: deck rewards ---
        var mergedRewards = Set(serverRewards)
        mergedRewards.formUnion(localStringSet("ghar.decks.rewarded"))

        // --- Merge: solo-game daily caps (audit #7) — applied below after the
        // active-child race guard so we never write stale child data.
        let hasServerGames = serverGames?.daily != nil

        // --- Merge: quiz stats (Gemini audit #3) — best streak +
        // total correct, max-merged both ways. The local counters
        // live in QuizStats (ghar.quiz.streakBest /
        // ghar.quiz.correctTotal); the server max-merges on POST,
        // so pushing the merged values is safe and idempotent.
        let localStreakBest = defaults.integer(forKey: "ghar.quiz.streakBest")
        let localCorrectTotal = defaults.integer(forKey: "ghar.quiz.correctTotal")
        let mergedStreakBest = max(localStreakBest, serverQuizStats?.streakBest ?? 0)
        let mergedCorrectTotal = max(localCorrectTotal, serverQuizStats?.correctTotal ?? 0)

        // --- Merge: Shaky Words (per-word latest updatedAt wins, including 0-miss tombstones) ---
        var serverShakyMap: [String: QuizMissed.Entry] = [:]
        if let entries = serverShaky?.entries {
            for e in entries {
                serverShakyMap[e.wordId] = QuizMissed.Entry(misses: e.misses, updatedAt: e.updatedAt)
            }
        } else if let missed = serverShaky?.missed {
            for (wid, count) in missed {
                serverShakyMap[wid] = QuizMissed.Entry(misses: count, updatedAt: 1)
            }
        }
        var mergedShaky = serverShakyMap
        let localShaky = QuizMissed.entries
        var shakyToPush: [(wordId: String, entry: QuizMissed.Entry)] = []
        for (wid, loc) in localShaky {
            if let srv = serverShakyMap[wid] {
                if loc.updatedAt > srv.updatedAt {
                    mergedShaky[wid] = loc
                    shakyToPush.append((wid, loc))
                }
            } else {
                mergedShaky[wid] = loc
                shakyToPush.append((wid, loc))
            }
        }

        // --- Merge: Danfe map (Phase 5.4) — union of found places;
        // the Explorer award sticks once either side has granted it. ---
        var mergedMapFound = Set(serverMap.found)
        mergedMapFound.formUnion(localStringSet("ghar.map.found"))
        let mergedExplorerAwarded = serverMap.explorerAwarded
            || (defaults.string(forKey: "ghar.map.completed") ?? "") == "1"

        // --- Merge: leaderboard identity (server wins when set; else a
        // local identity for THIS child is pushed up so it survives on
        // other devices) ---
        let serverGroup = serverIdentity.groupCode ?? ""
        let serverNick = serverIdentity.nickname ?? ""
        let serverGName = serverIdentity.groupName ?? ""
        let localGroup = defaults.string(forKey: "ghar.leaderboard.groupCode") ?? ""
        let localNick = defaults.string(forKey: "ghar.leaderboard.nickname") ?? ""
        let localGName = defaults.string(forKey: "ghar.leaderboard.groupName") ?? ""
        let localIdentityChild = defaults.string(forKey: "ghar.leaderboard.childId") ?? ""
        let serverHasIdentity = !serverGroup.isEmpty && !serverNick.isEmpty
        let localHasIdentity = !localGroup.isEmpty && !localNick.isEmpty
        var mergedGroup = serverGroup
        var mergedNick = serverNick
        var mergedGName = serverGName
        var pushIdentity = false
        if serverHasIdentity {
            // Server wins: adopt it (this also switches the device's
            // board when the active learner changes).
        } else if localHasIdentity && (localIdentityChild.isEmpty || localIdentityChild == childId) {
            // No server identity; the local one belongs to this child
            // (or was never tied to one) — push it up.
            mergedGroup = localGroup; mergedNick = localNick; mergedGName = localGName
            pushIdentity = true
        } else if localHasIdentity {
            // The local identity belongs to a different child and this
            // child has none on the server — clear it so the setup flow
            // shows for this child (the other child's identity is safe
            // on the server if it was ever pushed).
            mergedGroup = ""; mergedNick = ""; mergedGName = ""
        }

        // --- Write the merged values locally (nothing decreases) ---
        // Defense in depth: verify the active child hasn't changed while
        // pulling from the server before mutating local UserDefaults.
        guard defaults.string(forKey: "ghar.account.childId") == childId else { return }
        // A learner with real server progress is NOT new, whatever this
        // device thinks. Tour/welcome flags are device-local, so a
        // returning family on a fresh phone got the full first-time
        // treatment after signing in. Server progress settles it.
        if (serverProgress.xp ?? 0) > 0 || !serverMissions.isEmpty
            || !serverShop.isEmpty || !serverRewards.isEmpty
            || serverProgress.heard.values.contains(where: { !$0.isEmpty }) {
            defaults.set(true, forKey: "ghar.welcome.played")
            defaults.set(true, forKey: "ghar.myghar.toured")
            defaults.set(true, forKey: "ghar.lessonTour.done")
        }
        if mergedSpendable != localSpendable { localSpendable = mergedSpendable }
        if mergedQuiz > localQuizFreeUsed { localQuizFreeUsed = mergedQuiz }
        if let orderData = try? JSONEncoder().encode(shopOrder) {
            defaults.set(orderData, forKey: "ghar.shop.order")
        }
        if let daily = serverGames?.daily {
            for (game, row) in daily {
                SoloGameRewards.seedFromServer(game: game, day: row.day ?? "",
                    paid: row.paid ?? 0, xpToday: row.xpToday ?? 0)
            }
        }
        // Mark milestone celebrations already shown BEFORE writing synced
        // missions so switching back to a child who already unlocked Bhunte
        // or the golden soccer ball doesn't re-fire colliding sheets.
        if mergedShop.contains("dog") {
            defaults.set(true, forKey: "ghar.dog.celebrated")
        }
        if mergedShop.contains("goldsoccerball") {
            defaults.set(true, forKey: "ghar.ball.celebrated")
        }
        saveStringSet(mergedHeard, key: "ghar.heard.words")
        saveStringSet(Set(mergedMissions.filter { $0.value == "verified" }.keys), key: "ghar.missions.verified")
        // `ghar.missions.completed` holds ALL finished missions (both "done"
        // and "verified", including teen missions) — every mission counter,
        // Bhunte dog unlock, and teen reward reads this set.
        saveStringSet(Set(mergedMissions.keys), key: "ghar.missions.completed")
        // Keep items the child intentionally "Put away" in storage instead of
        // pulling them right back out onto the room on every sync.
        saveStringSet(mergedShop.subtracting(localStored), key: "ghar.shop.owned")
        defaults.set(mergedStreak.count, forKey: "ghar.streak.count")
        defaults.set(mergedStreak.lastDay, forKey: "ghar.streak.lastDay")
        defaults.set(mergedStreak.dailyDone, forKey: "ghar.daily.done")
        defaults.set(mergedStreak.dailyQuizDate, forKey: "ghar.daily.quizDate")
        defaults.set(mergedStreak.dailyQuizCount, forKey: "ghar.daily.quizCount")
        Streak.checkMilestones(mergedStreak.count)
        // Quiz stats (Gemini audit #3): the merged best streak and
        // total correct, so the leaderboard boards match the server.
        defaults.set(mergedStreakBest, forKey: "ghar.quiz.streakBest")
        defaults.set(mergedCorrectTotal, forKey: "ghar.quiz.correctTotal")
        if serverShaky != nil {
            QuizMissed.applyMerged(mergedShaky)
        }
        // Keep `done` letters in `ghar.writing.traced` locally so tracing an
        // already-mastered letter can't farm infinite +2 XP after every sync.
        saveCSVSet(mergedTraced.union(mergedDone), key: "ghar.writing.traced")
        saveCSVSet(mergedDone, key: "ghar.writing.done")
        saveStringSet(mergedGiftBoxes, key: "ghar.giftbox.opened")
        saveStringSet(mergedTaught, key: "ghar.buddy.taught")
        defaults.set(mergedFedCount, forKey: "ghar.buddy.fed")
        defaults.set(mergedFedDate, forKey: "ghar.buddy.fedDate")
        defaults.set(mergedBuddyName, forKey: "ghar.buddy.name")
        defaults.set(mergedBones, forKey: "ghar.dog.bones")
        // Track bonesSyncedXP against *spendable* XP (`ghar.xp.total`), NOT
        // lifetime bones — otherwise spending XP in the shop made bonesSyncedXP
        // higher than totalXP and blocked earning new bones until recouped!
        defaults.set(localSpendable, forKey: "ghar.dog.bonesSyncedXP")
        defaults.set(true, forKey: "ghar.dog.bonesInit")
        saveStringSet(mergedSetBonuses, key: "ghar.sets.awarded")
        defaults.set(mergedLevel, forKey: "ghar.dog.stage")
        defaults.set(mergedDogName, forKey: "ghar.dog.name")
        defaults.set(mergedHouseName, forKey: "ghar.house.name")
        defaults.set(mergedNameEN, forKey: "ghar.myname.english")
        defaults.set(mergedNameNE, forKey: "ghar.myname.devanagari")
        saveStringSet(mergedRewards, key: "ghar.decks.rewarded")
        saveStringSet(mergedMapFound, key: "ghar.map.found")
        if mergedExplorerAwarded {
            defaults.set("1", forKey: "ghar.map.completed")
        }
        defaults.set(mergedGroup, forKey: "ghar.leaderboard.groupCode")
        defaults.set(mergedNick, forKey: "ghar.leaderboard.nickname")
        defaults.set(mergedGName, forKey: "ghar.leaderboard.groupName")
        defaults.set(mergedGroup.isEmpty || mergedNick.isEmpty ? "" : childId,
                     forKey: "ghar.leaderboard.childId")
        WidgetSharedStore.syncFromApp()

        // --- Push the merged values back up (per-domain; one bad call
        // must not block the rest, so each push swallows its own error
        // and the next sync retries it) ---
        if hasServerGames {
            for game in SoloGameRewards.syncedGames {
                await pushGameCap(game: game,
                    paid: SoloGameRewards.paidGamesToday(game),
                    xpToday: SoloGameRewards.xpPaidToday(game),
                    day: SoloGameRewards.todayEastern)
            }
        }
        var serverXP = serverProgress.xp ?? 0
        do {
            serverXP = try await pushXP(childId: childId, target: mergedLifetime,
                                        quizFreeUsed: mergedQuiz, from: serverXP)
        } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }

        // Heard, per deck (only decks whose list changed).
        let deckMap = wordDeckMap()
        var heardByDeck: [String: [String]] = [:]
        for word in mergedHeard {
            if let deck = deckMap[word] { heardByDeck[deck, default: []].append(word) }
        }
        for (deckId, words) in heardByDeck {
            let serverWords = Set(serverProgress.heard[deckId] ?? [])
            guard Set(words) != serverWords else { continue }
            do {
                _ = try await post("/accounts/children/\(childId)/progress",
                    body: ["deck_id": deckId, "heard": Array(Set(words)).sorted(),
                           "xp": serverXP, "quiz_free_used": mergedQuiz])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }

        for (missionId, status) in mergedMissions where serverMissions[missionId] != status {
            do {
                try await postOK("/accounts/children/\(childId)/missions",
                    body: ["mission_id": missionId, "status": status])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }

        for itemId in mergedShop {
            // Only push real catalog shop items to /shop — non-shop prizes
            // (dog, quiz50, streakCrown, etc.) and mystery treasures must not
            // enter /shop or they pollute shopOrder and Parent Dashboard.
            guard Self.shopPrices[itemId] != nil else { continue }
            // Map the app id back to the server id (audit R5:
            // "buddy" in the app is "suga" on the server/website).
            // Compare against the server id so a website-bought
            // Suga is not re-posted, and an app-bought Suga is
            // stored as "suga" where the website can see it.
            let serverId = itemId == "buddy" ? "suga" : itemId
            guard !serverShop.contains(serverId) else { continue }
            do {
                try await postOK("/accounts/children/\(childId)/shop", body: ["item_id": serverId])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }

        // Mystery-box treasures (Gemini audit follow-up): push local
        // mystery-pool items the server doesn't have to /mystery, so a
        // treasure earned in an iOS Mystery Box shows in the web's
        // "Mystery treasures earned" shelf. The server POST is
        // idempotent (ON CONFLICT DO NOTHING), so this is safe.
        for itemId in mergedShop where Self.mysteryTreasureIds.contains(itemId) {
            guard !serverMystery.contains(itemId) else { continue }
            do {
                try await postOK("/accounts/children/\(childId)/mystery", body: ["item_id": itemId])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }

        if serverWinsStreak == false
            || (serverStreak.count ?? 0) != mergedStreak.count
            || (serverStreak.dailyDone ?? "") != mergedStreak.dailyDone
            || (serverStreak.dailyQuizDate ?? "") != mergedStreak.dailyQuizDate
            || (serverStreak.dailyQuizCount ?? 0) != mergedStreak.dailyQuizCount {
            do {
                try await postOK("/accounts/children/\(childId)/streak", body: [
                    "count": mergedStreak.count, "last_day": mergedStreak.lastDay,
                    "daily_done": mergedStreak.dailyDone,
                    "daily_quiz_date": mergedStreak.dailyQuizDate,
                    "daily_quiz_count": mergedStreak.dailyQuizCount,
                ])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }

        // Quiz stats (Gemini audit #3): push the merged best streak
        // and total correct when the server is behind. The server
        // max-merges on POST, so this is safe and idempotent.
        if mergedStreakBest != (serverQuizStats?.streakBest ?? 0)
            || mergedCorrectTotal != (serverQuizStats?.correctTotal ?? 0) {
            do {
                try await postOK("/accounts/children/\(childId)/quiz-stats", body: [
                    "streak_best": mergedStreakBest, "correct_total": mergedCorrectTotal,
                ])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }
        if serverShaky != nil && !shakyToPush.isEmpty {
            let payload: [[String: Any]] = shakyToPush.map {
                ["word_id": $0.wordId, "misses": $0.entry.misses, "updated_at": $0.entry.updatedAt]
            }
            do {
                try await postOK("/accounts/children/\(childId)/shaky-words", body: ["words": payload])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }

        for word in mergedTraced where !serverWriting.traced.contains(word) && !serverWriting.done.contains(word) {
            do {
                try await postOK("/accounts/children/\(childId)/writing",
                    body: ["word_id": word, "status": "traced"])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }
        for word in mergedDone where !serverWriting.done.contains(word) {
            do {
                try await postOK("/accounts/children/\(childId)/writing",
                    body: ["word_id": word, "status": "done"])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }
        for word in mergedTraceXP where !serverWriting.tracexp.contains(word) {
            do {
                try await postOK("/accounts/children/\(childId)/writing",
                    body: ["trace_xp": word])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }
        for section in mergedGiftBoxes where !serverWriting.boxesGranted.contains(section) {
            do {
                try await postOK("/accounts/children/\(childId)/writing",
                    body: ["section": section])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }

        for word in mergedTaught where !serverSuga.taught.contains(word) {
            do {
                try await postOK("/accounts/children/\(childId)/suga", body: ["word_id": word])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }
        if mergedFedCount != (serverSuga.fedCount ?? 0) || mergedFedDate != (serverSuga.fedDate ?? "")
            || mergedBuddyName != (serverSuga.name ?? "") {
            do {
                try await postOK("/accounts/children/\(childId)/suga", body: [
                    "fed_date": mergedFedDate, "fed_count": mergedFedCount,
                    "name": mergedBuddyName,
                ])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }

        do {
            let bonuses = try JSONEncoder().encode(Array(mergedSetBonuses).sorted())
            try await postOK("/accounts/children/\(childId)/myghar", body: [
                "dog_name": mergedDogName, "house_name": mergedHouseName,
                "bones": mergedBones, "free_used": mergedFreeUsed,
                "set_bonuses_json": String(data: bonuses, encoding: .utf8) ?? "[]",
                "level_claimed_json": "\(mergedLevel)",
            ])
        } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }

        if !mergedNameEN.isEmpty || !mergedNameNE.isEmpty {
            if mergedNameEN != (serverMyName.english ?? "") || mergedNameNE != (serverMyName.devanagari ?? "") {
                do {
                    try await postOK("/accounts/children/\(childId)/myname",
                        body: ["english": mergedNameEN, "devanagari": mergedNameNE])
                } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
            }
        }

        for deckId in mergedRewards where !serverRewards.contains(deckId) {
            do {
                try await postOK("/accounts/children/\(childId)/deck-rewards",
                    body: ["deck_id": deckId])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }

        // Danfe map: push each merged place the server lacks, and the
        // Explorer award when it is granted but the server lacks it.
        // The POST is idempotent server-side (INSERT OR IGNORE).
        for placeId in mergedMapFound where !serverMap.found.contains(placeId) {
            do {
                try await postOK("/accounts/children/\(childId)/map",
                    body: ["place_id": placeId])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }
        if mergedExplorerAwarded && !serverMap.explorerAwarded {
            do {
                try await postOK("/accounts/children/\(childId)/map",
                    body: ["explorer_awarded": true])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }

        // Leaderboard identity (only when the merged identity came from
        // the local side — the server had none).
        if pushIdentity {
            do {
                try await postOK("/accounts/children/\(childId)/leaderboard-identity",
                    body: ["group_code": mergedGroup, "nickname": mergedNick,
                           "group_name": mergedGName])
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }

        // Spent: only once the lifetime has fully landed, so the
        // deduction can never 422 for lack of balance. The key is
        // deterministic, so a retry can never double-spend.
        if serverXP >= mergedLifetime && targetSpent > serverProgress.xpSpent {
            do {
                let amount = targetSpent - serverProgress.xpSpent
                let data = try await post("/accounts/children/\(childId)/spend", body: [
                    "amount": amount, "reason": "first-sync carry-over",
                    "key": "migrate-\(childId)-\(targetSpent)",
                ])
                _ = try decoder.decode(SpendAccept.self, from: data)
            } catch { lastError = (error as? AuthError)?.message ?? error.localizedDescription }
        }
    }

    /// Push XP toward the target in chunks of at most 1,000 per call.
    /// Returns the server's XP after the push. The server clamps each
    /// day's gain to the 2,000 cap and returns what it accepted — when
    /// it stops increasing, the remainder waits for the next sync (the
    /// local lifetime keeps it, so nothing is lost).
    private func pushXP(childId: String, target: Int, quizFreeUsed: Int, from serverXP: Int) async throws -> Int {
        var current = serverXP
        // No XP gain but the quiz counter moved: one call carries it.
        if current >= target && quizFreeUsed > 0 {
            let data = try await post("/accounts/children/\(childId)/progress",
                body: ["xp": current, "quiz_free_used": quizFreeUsed])
            if let accepted = try? decoder.decode(ProgressAccept.self, from: data) {
                current = accepted.xp
            }
            return current
        }
        while current < target {
            let chunk = min(Self.maxXPPerCall, target - current)
            let data = try await post("/accounts/children/\(childId)/progress",
                body: ["xp": current + chunk, "quiz_free_used": quizFreeUsed])
            let accepted = try decoder.decode(ProgressAccept.self, from: data)
            guard accepted.xp > current else { break } // daily cap hit
            current = accepted.xp
        }
        return current
    }
}
