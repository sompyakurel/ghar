import SwiftUI

/// "For Grown-ups": a simple progress screen for parents, plus the
/// parent-account section (Phase 4: sign in to sync with the website).
/// Progress stats are read from on-device UserDefaults. Ghar has no
/// ads and no tracking; the only data that ever leaves the device is
/// your family's progress (when signed in) and a leaderboard nickname
/// + scores (only when a family chooses to join a group).
struct ParentsView: View {
    /// The content pack, so the dashboard can resolve deck / mission /
    /// word names. Nil until the pack loads — the dashboard link only
    /// appears once it is set.
    let pack: ContentPack?

    private enum GateTarget { case signIn, dashboard }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var auth: AuthService
    @ObservedObject private var premium = PremiumManager.shared
    @AppStorage("ghar.premium.unlocked") private var isUnlockedFlag = false
    @State private var pendingGateTarget: GateTarget?
    @State private var showingSignIn = false
    @State private var showingDashboard = false

    private var totalXP: Int {
        UserDefaults.standard.integer(forKey: "ghar.xp.total")
    }

    private var missionsDone: Int {
        let completedData = UserDefaults.standard.data(forKey: "ghar.missions.completed") ?? Data()
        let verifiedData = UserDefaults.standard.data(forKey: "ghar.missions.verified") ?? Data()
        let completed = (try? JSONDecoder().decode(Set<String>.self, from: completedData)) ?? []
        let verified = (try? JSONDecoder().decode(Set<String>.self, from: verifiedData)) ?? []
        return completed.union(verified).count
    }

    private var quizCorrect: Int {
        UserDefaults.standard.integer(forKey: "ghar.quiz.correctTotal")
    }

    private var quizBestStreak: Int {
        UserDefaults.standard.integer(forKey: "ghar.quiz.streakBest")
    }

    private var dayStreak: Int {
        Streak.activeCount
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Sign in below to sync progress between this device and gharlearn.com — same account, same learners, same unlock. Ghar has no ads and no tracking. The only data that ever leaves the device is your family's progress (when signed in) and a leaderboard nickname + scores (only when you join a group).")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Section("Progress") {
                    statRow("Total XP", value: "\(totalXP)")
                    statRow("Missions completed", value: "\(missionsDone)")
                    statRow("Quiz answers right", value: "\(quizCorrect)")
                    statRow("Best quiz streak", value: "\(quizBestStreak) in a row")
                    statRow("Day streak", value: dayStreak == 1 ? "1 day" : "\(dayStreak) days")
                }

                // Full per-child dashboard (Phase 5): the website's
                // parent dashboard, from the server — what each learner
                // did today, their progress, and everything that syncs.
                // No Ask Bhunte history here; Ask stays website-only.
                if pack != nil {
                    Section("Dashboard") {
                        Button {
                            pendingGateTarget = .dashboard
                        } label: {
                            HStack {
                                Text("📊 Parent dashboard")
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text("Per child, from the server")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("Parent account") {
                    if auth.isSignedIn {
                        HStack {
                            Text("Signed in")
                            Spacer()
                            Text(auth.email ?? "")
                                .foregroundStyle(.secondary)
                        }
                        Button("Manage account") { pendingGateTarget = .signIn }
                    } else {
                        Text("Not signed in. Progress on this device isn't synced yet.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("Sign in") { pendingGateTarget = .signIn }
                    }
                }

                Section("Premium") {
                    HStack {
                        Text("Ghar Premium")
                        Spacer()
                        Text(isUnlockedFlag ? "Unlocked ✓" : "Locked")
                            .foregroundStyle(isUnlockedFlag ? .green : .secondary)
                            .bold(isUnlockedFlag)
                    }
                    Text("One-time purchase, handled securely by Apple. No subscription.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("For Grown-ups")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: Binding(
                get: { pendingGateTarget != nil },
                set: { if !$0 { pendingGateTarget = nil } }
            )) {
                let target = pendingGateTarget
                ParentalGateView {
                    // The gate dismisses itself first; give the sheet a
                    // beat to close before the target sheet opens, or
                    // SwiftUI drops the second presentation.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        switch target {
                        case .signIn:
                            showingSignIn = true
                        case .dashboard:
                            showingDashboard = true
                        case .none:
                            break
                        }
                    }
                }
            }
            .sheet(isPresented: $showingSignIn) {
                SignInView()
            }
            .sheet(isPresented: $showingDashboard) {
                if let pack {
                    ParentDashboardView(pack: pack)
                }
            }
        }
    }

    private func statRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .bold()
                .monospacedDigit()
        }
    }
}
