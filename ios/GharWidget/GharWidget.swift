import WidgetKit
import SwiftUI

struct GharWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

struct GharWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> GharWidgetEntry {
        GharWidgetEntry(
            date: Date(),
            snapshot: WidgetSnapshot(streak: 7, xp: 350, wordNe: "नमस्ते", wordRom: "Namaste", wordEn: "Hello")
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (GharWidgetEntry) -> Void) {
        completion(GharWidgetEntry(date: Date(), snapshot: WidgetSharedStore.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<GharWidgetEntry>) -> Void) {
        let now = Date()
        let entry = GharWidgetEntry(date: now, snapshot: WidgetSharedStore.load(for: now))
        let fourHours = Calendar.current.date(byAdding: .hour, value: 4, to: now) ?? now.addingTimeInterval(14400)
        let midnightET = WidgetSharedStore.nextEasternMidnight(after: now)
        let nextRefresh = min(fourHours, midnightET.addingTimeInterval(60))
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

struct GharWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: GharWidgetEntry

    var body: some View {
        switch family {
        case .accessoryRectangular:
            lockScreenView
        case .systemMedium:
            mediumView
        default:
            smallView
        }
    }

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("🐶 Ghar")
                    .font(.caption.bold())
                    .foregroundStyle(.orange)
                Spacer()
                Text("🔥 \(entry.snapshot.streak)")
                    .font(.caption.bold())
            }
            Spacer(minLength: 2)
            Text(entry.snapshot.wordNe)
                .font(.title2.bold())
                .minimumScaleFactor(0.7)
                .lineLimit(1)
            Text(entry.snapshot.wordRom)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
            Text(entry.snapshot.wordEn)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text("⭐ \(entry.snapshot.xp) XP")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.orange)
        }
        .padding(4)
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [Color.orange.opacity(0.16), Color.yellow.opacity(0.06)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private var mediumView: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("🐶 Ghar · Nepali")
                    .font(.caption.bold())
                    .foregroundStyle(.orange)
                Text("Word of the Day")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(entry.snapshot.wordNe)
                    .font(.title.bold())
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                Text("\(entry.snapshot.wordRom) · \(entry.snapshot.wordEn)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 8) {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("🔥 \(entry.snapshot.streak)")
                        .font(.title2.bold())
                    Text(entry.snapshot.streak == 1 ? "day streak" : "day streak")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text("⭐ \(entry.snapshot.xp) XP")
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.orange.opacity(0.18))
                    .foregroundStyle(.orange)
                    .clipShape(Capsule())
            }
        }
        .padding(4)
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [Color.orange.opacity(0.16), Color.yellow.opacity(0.06)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private var lockScreenView: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("🐶 \(entry.snapshot.wordNe) · \(entry.snapshot.wordRom)")
                .font(.headline)
                .lineLimit(1)
            Text("\(entry.snapshot.wordEn) · 🔥 \(entry.snapshot.streak)d")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .containerBackground(for: .widget) { Color.clear }
    }
}

@main
struct GharWidgetBundle: WidgetBundle {
    var body: some Widget {
        GharStreakWidget()
    }
}

struct GharStreakWidget: Widget {
    let kind = "GharStreakWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: GharWidgetProvider()) { entry in
            GharWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Ghar · Nepali Word & Streak")
        .description("See Bhunte, your daily streak, and a Nepali Word of the Day right on your Home or Lock Screen.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}
