import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Shared data bridge between the main Ghar app and the Home/Lock Screen Widget.
/// Uses App Group `group.com.sompyakurel.Ghar` (falls back to `.standard` if
/// the App Group capability isn't provisioned yet on a local build).
struct WidgetSnapshot: Codable {
    let streak: Int
    let xp: Int
    let wordNe: String
    let wordRom: String
    let wordEn: String
    let streakLastDay: String?
    let wordDate: String?

    init(
        streak: Int,
        xp: Int,
        wordNe: String,
        wordRom: String,
        wordEn: String,
        streakLastDay: String? = nil,
        wordDate: String? = nil
    ) {
        self.streak = streak
        self.xp = xp
        self.wordNe = wordNe
        self.wordRom = wordRom
        self.wordEn = wordEn
        self.streakLastDay = streakLastDay
        self.wordDate = wordDate
    }
}

enum WidgetSharedStore {
    static let appGroupID = "group.com.sompyakurel.Ghar"
    private static let key = "ghar.widget.snapshot"

    private static var defaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    /// Built-in Word-of-the-Day rotation so the widget always displays a real
    /// Nepali word immediately after install.
    static let fallbackWords: [(ne: String, rom: String, en: String)] = [
        ("नमस्ते", "Namaste", "Hello"),
        ("धन्यवाद", "Dhanyabad", "Thank you"),
        ("आमा", "Aama", "Mother"),
        ("बुबा", "Buwa", "Father"),
        ("घर", "Ghar", "Home"),
        ("पानी", "Pani", "Water"),
        ("मःमः", "Momo", "Dumplings"),
        ("कुकुर", "Kukur", "Dog"),
        ("बिरालो", "Biralo", "Cat"),
        ("सुगा", "Suga", "Parrot"),
        ("हिमाल", "Himal", "Mountain"),
        ("फूल", "Phool", "Flower"),
        ("तारा", "Tara", "Star"),
        ("घाम", "Ghaam", "Sun"),
        ("माया", "Maya", "Love"),
    ]

    static func easternDayString(for date: Date = Date()) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = TimeZone(identifier: "America/New_York")
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }

    static func nextEasternMidnight(after date: Date = Date()) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        let startOfToday = cal.startOfDay(for: date)
        return cal.date(byAdding: .day, value: 1, to: startOfToday) ?? date.addingTimeInterval(14400)
    }

    private static func activeStreak(count: Int, lastDay: String, on date: Date) -> Int {
        guard count > 0, !lastDay.isEmpty else { return 0 }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        let today = easternDayString(for: date)
        let yesterday = easternDayString(for: cal.date(byAdding: .day, value: -1, to: date) ?? date)
        return (lastDay == today || lastDay == yesterday) ? count : 0
    }

    static func wordOfTheDay(for date: Date = Date()) -> (ne: String, rom: String, en: String) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        let day = cal.ordinality(of: .day, in: .year, for: date) ?? 1
        return fallbackWords[day % fallbackWords.count]
    }

    static func load(for date: Date = Date()) -> WidgetSnapshot {
        let today = easternDayString(for: date)
        let wod = wordOfTheDay(for: date)
        guard let data = defaults.data(forKey: key),
              let snap = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) else {
            return WidgetSnapshot(streak: 0, xp: 0, wordNe: wod.ne, wordRom: wod.rom, wordEn: wod.en, streakLastDay: nil, wordDate: today)
        }
        // Recompute streak freshness against `date` so an expired streak resets
        // to 0 on the Home Screen even when the user hasn't opened the app.
        let freshStreak: Int
        if let lastDay = snap.streakLastDay {
            freshStreak = activeStreak(count: snap.streak, lastDay: lastDay, on: date)
        } else {
            freshStreak = snap.streak
        }
        // Rotate Word of the Day when the cached word is from an earlier day.
        let useCachedWord = (snap.wordDate == today) && !snap.wordNe.isEmpty
        return WidgetSnapshot(
            streak: freshStreak,
            xp: snap.xp,
            wordNe: useCachedWord ? snap.wordNe : wod.ne,
            wordRom: useCachedWord ? snap.wordRom : wod.rom,
            wordEn: useCachedWord ? snap.wordEn : wod.en,
            streakLastDay: snap.streakLastDay,
            wordDate: today
        )
    }

    /// Called by the main app on launch / foreground / background to push
    /// the learner's latest streak, XP, and recorded Word of the Day to the widget.
    static func syncFromApp(wordOfTheDay customWOD: (ne: String, rom: String, en: String)? = nil) {
        let now = Date()
        let today = easternDayString(for: now)
        let std = UserDefaults.standard
        let rawStreak = std.integer(forKey: "ghar.streak.count")
        let lastDay = std.string(forKey: "ghar.streak.lastDay") ?? ""
        let streak = activeStreak(count: rawStreak, lastDay: lastDay, on: now)
        let xp = std.integer(forKey: "ghar.xp.total")
        let wod = customWOD ?? {
            if let existing = defaults.data(forKey: key),
               let snap = try? JSONDecoder().decode(WidgetSnapshot.self, from: existing),
               snap.wordDate == today,
               !snap.wordNe.isEmpty {
                return (snap.wordNe, snap.wordRom, snap.wordEn)
            }
            return wordOfTheDay(for: now)
        }()
        let snap = WidgetSnapshot(
            streak: streak,
            xp: xp,
            wordNe: wod.ne,
            wordRom: wod.rom,
            wordEn: wod.en,
            streakLastDay: lastDay,
            wordDate: today
        )
        if let data = try? JSONEncoder().encode(snap) {
            defaults.set(data, forKey: key)
        }
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
}
