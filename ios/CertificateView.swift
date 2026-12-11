import SwiftUI

/// Certificate of Achievement (Phase 5.3) — the all-decks prize.
/// Mirrors the website's certificate.html: a lock screen until every
/// deck is complete, then the certificate card. The award date is
/// recorded server-side (POST /certificate, first time only) when the
/// learner is signed in, so it stays the same on every device; a
/// guest learner gets a date stored on this device instead.
struct CertificateView: View {
    let decks: [Deck]

    @AppStorage("ghar.account.childId") private var childId = ""
    @AppStorage("ghar.account.childName") private var childName = ""
    @AppStorage("ghar.cert.name") private var localName = ""
    @AppStorage("ghar.cert.date") private var localCertDate = ""
    // Certificate customization (Som, 2026-12-06): the learner picks
    // the name on the certificate, a color theme, and an optional
    // personal message. Stored on this device; the award date and the
    // server name stay authoritative.
    @AppStorage("ghar.cert.customName") private var customName = ""
    @AppStorage("ghar.cert.message") private var customMessage = ""
    @AppStorage("ghar.cert.style") private var styleID = "classic"
    @AppStorage("ghar.cert.titleStyle") private var titleStyleID = "neprican"
    @AppStorage("ghar.dog.stage") private var dogStage = 0
    @StateObject private var certBhunte = BhunteRiveDriver()

    private var certBhunteSpriteName: String {
        dogStage >= 2 ? "bhunte_3d_big_idle" : "bhunte_3d_idle"
    }

    /// Selectable wording for the certificate's main headline so families
    /// anywhere in the world can pick the style that fits them best.
    private struct CertTitleOption {
        let id: String
        let chipLabel: String
        let leadIn: (Int) -> String
        let headline: String
        let nepali: String
        let isLong: Bool
    }

    private static let titleOptions: [CertTitleOption] = [
        CertTitleOption(
            id: "neprican",
            chipLabel: "Certified Neprican",
            leadIn: { "has completed all \($0) lessons and is hereby" },
            headline: "Certified Neprican",
            nepali: "प्रमाणित नेप्रिकन",
            isLong: false
        ),
        CertTitleOption(
            id: "completed",
            chipLabel: "Completed All Lessons",
            leadIn: { _ in "has proudly" },
            headline: "Successfully completed all lessons on Ghar Learn Nepali",
            nepali: "सबै नेपाली पाठ सफलतापूर्वक पूरा",
            isLong: true
        ),
        CertTitleOption(
            id: "champion",
            chipLabel: "Nepali Language Champion",
            leadIn: { "has completed all \($0) lessons and earned the title" },
            headline: "Nepali Language Champion",
            nepali: "नेपाली भाषा विजेता",
            isLong: false
        ),
    ]

    private var titleOption: CertTitleOption {
        Self.titleOptions.first(where: { $0.id == titleStyleID }) ?? Self.titleOptions[0]
    }

    /// One certificate color theme: the border + the accent color.
    private struct CertTheme {
        let id: String
        let label: String
        let border: Color
        let accent: Color
    }

    private static let themes: [CertTheme] = [
        CertTheme(id: "classic", label: "Classic", border: .orange, accent: .green),
        CertTheme(id: "forest", label: "Forest", border: .green, accent: .mint),
        CertTheme(id: "ocean", label: "Ocean", border: .blue, accent: .cyan),
        CertTheme(id: "royal", label: "Royal", border: .purple, accent: .indigo),
        CertTheme(id: "sunset", label: "Sunset", border: .pink, accent: .red),
    ]

    private var theme: CertTheme {
        Self.themes.first(where: { $0.id == styleID }) ?? Self.themes[0]
    }

    @State private var certDate: String?
    @State private var serverName: String?
    @State private var isLoading = false
    // Named errorMessage, not error: a catch clause binds its own
    // immutable `error`, which would shadow a state property called
    // `error` and refuse the assignment.
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss

    private var completedCount: Int { decks.filter { DeckProgress.isComplete($0) }.count }
    private var totalCount: Int { decks.count }
    private var allDone: Bool { totalCount > 0 && completedCount == totalCount }
    private var remaining: Int { max(totalCount - completedCount, 0) }

    /// The name on the certificate: the user's custom name first (set
    /// in Customize below), then the server's (authoritative when
    /// signed in), else the active learner, else the locally typed name.
    private var displayName: String {
        if !customName.isEmpty { return customName }
        if let serverName, !serverName.isEmpty { return serverName }
        if !childName.isEmpty { return childName }
        return localName
    }

    private var displayDate: String {
        if let certDate, !certDate.isEmpty { return certDate }
        if !localCertDate.isEmpty { return localCertDate }
        return ""
    }

    /// The text shared by the ShareLink on the earned certificate.
    private var shareText: String {
        let name = displayName.isEmpty ? "A learner" : displayName
        let date = displayDate.isEmpty ? "" : " Awarded \(displayDate)."
        switch titleOption.id {
        case "completed":
            return "🏆 \(name) successfully completed all \(totalCount) lessons on Ghar — Learn Nepali!\(date)"
        case "champion":
            return "🏆 \(name) is a Nepali Language Champion! They completed all \(totalCount) lessons in Ghar — Learn Nepali.\(date)"
        default:
            return "🏆 \(name) is a Certified Neprican! They completed all \(totalCount) lessons in Ghar — Learn Nepali.\(date)"
        }
    }

    private var isSignedIn: Bool {
        KeychainStore.loadSessionToken() != nil && !childId.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                if isLoading {
                    ProgressView()
                        .padding(.top, 40)
                } else if allDone {
                    certCard
                    if let img = renderedCertificateImage() {
                        ShareLink(
                            item: img,
                            subject: Text("Ghar Certificate"),
                            message: Text(shareText),
                            preview: SharePreview("Ghar Certificate", image: img)
                        ) {
                            Label("Share certificate", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        ShareLink(item: shareText) {
                            Label("Share certificate", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    customizeCard
                } else {
                    lockCard
                    VStack(spacing: 8) {
                        Text("👀 Preview — unlocks to share at \(totalCount)/\(totalCount)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Color.orange.opacity(0.14))
                            .clipShape(Capsule())
                        certCard
                            .opacity(0.92)
                    }
                    customizeCard
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
            }
            .padding()
        }
        .navigationTitle("Certificate")
        .task { await load() }
    }

    // MARK: - Lock state (not all decks done yet)

    private var lockCard: some View {
        VStack(spacing: 16) {
            Text("📜").font(.system(size: 64))
            Text("Your certificate is waiting")
                .font(.title2).bold()
                .multilineTextAlignment(.center)
            Text("Complete all \(totalCount) lessons to earn your Ghar Certificate of Achievement.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            ProgressView(value: Double(completedCount), total: Double(max(totalCount, 1)))
                .tint(.orange)
            Text("\(completedCount) of \(totalCount) lessons done · \(remaining) to go")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("Keep learning →") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .padding()
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.06), radius: 4, x: 0, y: 2)
    }

    // MARK: - Earned state (all decks done)

    private var certCard: some View {
        VStack(spacing: 8) {
            Text("🎉").font(.system(size: 40))
            VStack(spacing: 6) {
                RiveBhunteView(
                    stage: dogStage,
                    driver: certBhunte,
                    autoCelebrateOnAppear: allDone,
                    onTap: { DogBark.play() }
                )
                .frame(width: 112, height: 112)
                Text("🏠 GHAR · LEARN NEPALI")
                    .font(.caption).bold()
                    .foregroundStyle(.secondary)
                Text("Certificate of Achievement")
                    .font(.title).bold()
                    .multilineTextAlignment(.center)
                Text("This certifies that")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if isSignedIn || !customName.isEmpty {
                    Text(displayName.isEmpty ? "Learner" : displayName)
                        .font(.title2).bold()
                        .multilineTextAlignment(.center)
                } else {
                    TextField("Type your name here", text: $localName)
                        .font(.title2).bold()
                        .multilineTextAlignment(.center)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .padding(.horizontal)
                }
                Text(titleOption.leadIn(totalCount))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text(titleOption.headline)
                    .font(titleOption.isLong ? .title2.bold() : .title.bold())
                    .foregroundStyle(theme.accent)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 6)
                Text(titleOption.nepali)
                    .font(.title3)
                    .multilineTextAlignment(.center)
                if !customMessage.isEmpty {
                    Text("“\(customMessage)”")
                        .font(.subheadline)
                        .italic()
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                if !displayDate.isEmpty {
                    Text("Awarded \(displayDate)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(theme.border.opacity(0.4), lineWidth: 2)
            )
            .shadow(color: .black.opacity(0.06), radius: 4, x: 0, y: 2)
        }
    }

    @MainActor
    private func renderedCertificateImage() -> Image? {
        let card = VStack(spacing: 8) {
            Text("🎉").font(.system(size: 40))
            VStack(spacing: 8) {
                Group {
                    if let img = myGharSprite(certBhunteSpriteName) ?? myGharSprite("bhunte_3d_idle") {
                        img.resizable().scaledToFit()
                    } else {
                        Text("🐶").font(.system(size: 64))
                    }
                }
                .frame(width: 112, height: 112)
                Text("🏠 GHAR · LEARN NEPALI")
                    .font(.caption).bold()
                    .foregroundStyle(.secondary)
                Text("Certificate of Achievement")
                    .font(.title).bold()
                    .multilineTextAlignment(.center)
                Text("This certifies that")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(displayName.isEmpty ? "Learner" : displayName)
                    .font(.title2).bold()
                    .multilineTextAlignment(.center)
                Text(titleOption.leadIn(totalCount))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text(titleOption.headline)
                    .font(titleOption.isLong ? .title2.bold() : .title.bold())
                    .foregroundStyle(theme.accent)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 6)
                Text(titleOption.nepali)
                    .font(.title3)
                    .multilineTextAlignment(.center)
                if !customMessage.isEmpty {
                    Text("“\(customMessage)”")
                        .font(.subheadline)
                        .italic()
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                if !displayDate.isEmpty {
                    Text("Awarded \(displayDate)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(theme.border.opacity(0.6), lineWidth: 3)
            )
        }
        .padding(24)
        .frame(width: 440)
        .background(Color.white)
        .environment(\.colorScheme, .light)

        let renderer = ImageRenderer(content: card)
        renderer.scale = 3.0
        guard let uiImage = renderer.uiImage else { return nil }
        return Image(uiImage: uiImage)
    }

    // MARK: - Customize (Som, 2026-12-06)

    /// Name, color theme, and an optional personal message for the
    /// certificate. Changes apply live to the card above.
    private var customizeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Customize your certificate")
                .font(.headline)
            TextField("Name on certificate", text: $customName)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
            Text("Certificate title")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            VStack(spacing: 8) {
                ForEach(Self.titleOptions, id: \.id) { option in
                    Button(action: { titleStyleID = option.id }) {
                        HStack(spacing: 10) {
                            Image(systemName: titleStyleID == option.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(titleStyleID == option.id ? theme.accent : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.headline)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                Text(option.nepali)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 8)
                        .padding(.horizontal, 12)
                        .background(titleStyleID == option.id ? theme.accent.opacity(0.12) : Color(.secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(titleStyleID == option.id ? theme.accent : Color.clear, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("Color theme")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Self.themes, id: \.id) { option in
                        Button(action: { styleID = option.id }) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(option.border)
                                    .frame(width: 14, height: 14)
                                Text(option.label)
                                    .font(.subheadline)
                            }
                            .padding(.vertical, 6)
                            .padding(.horizontal, 10)
                            .background(styleID == option.id ? option.border.opacity(0.15) : Color(.secondarySystemBackground))
                            .clipShape(Capsule())
                            .overlay(
                                Capsule()
                                    .stroke(styleID == option.id ? option.border : Color.clear, lineWidth: 2)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
            TextField("Add a personal message (optional)", text: $customMessage)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
        }
        .padding()
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.06), radius: 4, x: 0, y: 2)
    }

    // MARK: - Load + award

    private struct ProgressResponse: Decodable {
        let certEarnedAt: Double?
    }

    private struct CertificateResponse: Decodable {
        let name: String?
        let certDate: String?
    }

    private static func formatDate(_ timestamp: Double) -> String {
        let date = Date(timeIntervalSince1970: timestamp)
        let formatter = DateFormatter()
        formatter.dateFormat = "MMMM d, yyyy"
        formatter.locale = Locale(identifier: "en_US")
        return formatter.string(from: date)
    }

    private func load() async {
        guard allDone else { return }
        if isSignedIn {
            isLoading = true
            defer { isLoading = false }
            do {
                // The server is the source of truth for the award date.
                let progressData = try await AuthService.shared.authorizedData(
                    path: "/accounts/children/\(childId)/progress",
                    method: "GET", jsonBody: nil)
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                let progress = try decoder.decode(ProgressResponse.self, from: progressData)
                if let earnedAt = progress.certEarnedAt {
                    certDate = Self.formatDate(earnedAt)
                    return
                }
                // All decks done and never awarded: record it now.
                // The server only stamps the first time (idempotent).
                let certData = try await AuthService.shared.authorizedData(
                    path: "/accounts/children/\(childId)/certificate",
                    method: "POST", jsonBody: nil)
                let cert = try decoder.decode(CertificateResponse.self, from: certData)
                serverName = cert.name
                certDate = cert.certDate
            } catch {
                // A failed award doesn't hide the certificate — it was
                // earned locally. The date just isn't server-confirmed
                // yet; the next visit retries the award.
                errorMessage = "Couldn't reach the server to record the award — your certificate is still earned, just try again later for the official date."
            }
        } else {
            // Guest: the award date lives on this device (same as the
            // website's guest flow). Stamp it the first time all decks
            // are done.
            if localCertDate.isEmpty {
                localCertDate = Self.formatDate(Date().timeIntervalSince1970)
            }
            certDate = localCertDate
        }
    }
}
