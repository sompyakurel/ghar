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

    /// The name on the certificate: the server's (authoritative when
    /// signed in), else the active learner, else the locally typed name.
    private var displayName: String {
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
        return "🏆 \(name) is a Certified Neprican! They completed all \(totalCount) lessons in Ghar — Learn Nepali.\(date)"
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
                    // Share the achievement (audit R13) — the
                    // certificate had no share or save affordance.
                    ShareLink(item: shareText) {
                        Label("Share certificate", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    lockCard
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
            Text("Complete all \(totalCount) lessons to earn your Certified Neprican certificate.")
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
                Text("🐶").font(.system(size: 64))
                Text("🏠 GHAR · LEARN NEPALI")
                    .font(.caption).bold()
                    .foregroundStyle(.secondary)
                Text("Certificate of Achievement")
                    .font(.title).bold()
                    .multilineTextAlignment(.center)
                Text("This certifies that")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if isSignedIn {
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
                Text("has completed all \(totalCount) lessons and is hereby")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text("Certified Neprican")
                    .font(.title).bold()
                    .foregroundStyle(.green)
                Text("प्रमाणित नेप्रिकन")
                    .font(.title3)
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
                    .stroke(Color.orange.opacity(0.4), lineWidth: 2)
            )
            .shadow(color: .black.opacity(0.06), radius: 4, x: 0, y: 2)
        }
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
