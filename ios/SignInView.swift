import SwiftUI

/// Parent account sign-in (Phase 4, code-only per D4 — no magic link in
/// the app, the link stays web-only). Presented from ParentsView ("For
/// Grown-ups") behind the ParentalGateView hold.
///
/// Flow: parent enters an email -> the server sends a 6-digit code by
/// email (10 minutes, single-use) -> the code exchanges for a 30-day
/// session. The server creates the parent row on the first request, so
/// sign-up and sign-in are the same step. The same email signs in on
/// gharlearn.com — one account, one progress record, one $7.99 unlock.
///
/// After signing in, the parent picks which learner this device is for.
/// Picking a learner runs the first sign-in merge (SyncEngine): the
/// device's progress and the server's record are max-merged, so nothing
/// is ever lost on either side.
struct SignInView: View {
    @EnvironmentObject private var auth: AuthService
    @StateObject private var sync = SyncEngine.shared
    @Environment(\.dismiss) private var dismiss

    /// The learner this device is signed in as. SyncEngine reads this.
    @AppStorage("ghar.account.childId") private var activeChildId = ""
    @AppStorage("ghar.account.childName") private var activeChildName = ""

    @State private var email = ""
    @State private var code = ""
    @State private var codeSent = false

    /// Explicit keyboard focus. The email field stopped taking focus in
    /// the simulator after a restart (tap-to-focus went dead), so the
    /// field is driven by focus state instead of relying on the tap.
    private enum Field: Hashable { case email, code }
    @FocusState private var focusedField: Field?
    @State private var newChildName = ""
    @State private var showingAddChild = false
    @State private var showingSignOut = false
    @State private var showingDeleteStep1 = false
    @State private var showingDeleteStep2 = false

    private var emailLooksValid: Bool {
        email.contains("@") && email.contains(".")
    }

    private var codeLooksValid: Bool {
        code.count == 6 && code.allSatisfy(\.isNumber)
    }

    var body: some View {
        NavigationStack {
            List {
                if auth.isSignedIn {
                    accountSection
                    learnersSection
                    dangerSection
                } else {
                    signInSection
                }
            }
            .navigationTitle("Parent account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("Sign out?", isPresented: $showingSignOut) {
                Button("Sign out", role: .destructive) {
                    Task {
                        // Sync the active learner out first, then wipe
                        // the local keys — otherwise the next parent to
                        // sign in on this device inherits this child's
                        // progress (Gemini audit #1).
                        await sync.syncNow()
                        await auth.signOut()
                        sync.wipeLocalProgress()
                        activeChildId = ""
                        activeChildName = ""
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This device signs out. Your progress stays on the server — sign in again to get it back.")
            }
            .alert("Delete account?", isPresented: $showingDeleteStep1) {
                Button("Continue", role: .destructive) { showingDeleteStep2 = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This deletes the whole parent account from Ghar's server — every learner, all progress, all sessions. Your Ghar Premium purchase stays with your Apple ID, so signing in again and restoring it brings the unlock back.")
            }
            .alert("Are you sure?", isPresented: $showingDeleteStep2) {
                Button("Delete everything", role: .destructive) {
                    Task {
                        if await auth.deleteAccount() {
                            sync.forgetAllHouseHuntArchives()
                            sync.wipeLocalProgress(preservingHouseHunt: false)
                            activeChildId = ""
                            activeChildName = ""
                            dismiss()
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This can't be undone.")
            }
        }
    }

    // MARK: - Signed out

    private var signInSection: some View {
        Section {
            Text("Sign in with your email to sync progress between this device and gharlearn.com. The same email signs in on the website.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField("Parent's email", text: $email)
                .keyboardType(.emailAddress)
                .textContentType(.emailAddress)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .focused($focusedField, equals: .email)
                .onChange(of: email) { _, _ in auth.errorMessage = nil }
            if codeSent {
                TextField("6-digit code", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .focused($focusedField, equals: .code)
                    .onChange(of: code) { _, new in
                        code = String(new.filter(\.isNumber).prefix(6))
                        auth.errorMessage = nil
                    }
            }
            if let error = auth.errorMessage {
                Text(error).foregroundStyle(.red).font(.subheadline)
            }
            if !codeSent {
                Button("Send sign-in code") {
                    Task {
                        if await auth.requestCode(email: email) { codeSent = true }
                    }
                }
                .disabled(!emailLooksValid || auth.isLoading)
            } else {
                Button("Sign in") {
                    Task {
                        if await auth.verifyCode(email: email, code: code) {
                            // Link an Apple purchase made while signed
                            // out to this family (no-ops when this
                            // Apple ID owns nothing).
                            await PremiumManager.shared.claimAppleUnlock()
                        }
                    }
                }
                .disabled(!codeLooksValid || auth.isLoading)
                Button("Send a new code") {
                    Task {
                        code = ""
                        if await auth.requestCode(email: email) { codeSent = true }
                    }
                }
                .disabled(auth.isLoading)
            }
            if auth.isLoading {
                ProgressView().frame(maxWidth: .infinity, alignment: .center)
            }
        } header: {
            Text("Sign in")
        } footer: {
            Text("The code arrives by email and works for 10 minutes. A fresh request replaces any earlier code, so only the latest one works.")
        }
        .onAppear { focusedField = .email }
        .onChange(of: codeSent) { _, sent in if sent { focusedField = .code } }
    }

    // MARK: - Signed in

    private var accountSection: some View {
        Section("Signed in") {
            HStack {
                Text("Email")
                Spacer()
                Text(auth.email ?? "").foregroundStyle(.secondary)
            }
            Button("Sign out") { showingSignOut = true }
        }
    }

    private var learnersSection: some View {
        Section {
            if auth.children.isEmpty {
                Text("No learners yet. Add one to get started — first name only.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(auth.children) { child in
                Button {
                    // Switch through SyncEngine: it syncs the outgoing
                    // learner out, wipes the local keys, then merges
                    // the incoming learner in. Setting the childId
                    // directly here used to pour the previous child's
                    // XP and heard words into this one (Gemini audit #1).
                    Task { await sync.switchToChild(childId: child.id, name: child.name) }
                } label: {
                    HStack {
                        Text(child.name)
                        Spacer()
                        if child.id == activeChildId {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }
                .foregroundStyle(.primary)
                .disabled(sync.isSyncing)
            }
            if showingAddChild {
                TextField("Learner's first name", text: $newChildName)
                    .autocapitalization(.words)
                    .disableAutocorrection(true)
                Button("Add learner") {
                    Task {
                        let name = newChildName.trimmingCharacters(in: .whitespaces)
                        guard !name.isEmpty else { return }
                        if let child = await auth.createChild(name: name) {
                            newChildName = ""
                            showingAddChild = false
                            // A brand-new learner has nothing to merge
                            // (server record is empty), but the switch
                            // still wipes the previous learner's local
                            // keys first — otherwise their progress
                            // would pour into this brand-new child.
                            await sync.switchToChild(childId: child.id, name: child.name)
                        }
                    }
                }
                .disabled(newChildName.trimmingCharacters(in: .whitespaces).isEmpty || auth.isLoading)
            } else {
                Button("Add a learner") { showingAddChild = true }
            }
            if let error = auth.errorMessage {
                Text(error).foregroundStyle(.red).font(.subheadline)
            }
            if sync.isSyncing {
                Label("Syncing progress…", systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else if let error = sync.lastError {
                Text("Sync didn't finish: \(error)")
                    .foregroundStyle(.red).font(.subheadline)
            }
        } header: {
            Text("Learners")
        } footer: {
            Text("Tap a learner to make this device theirs. Progress syncs for the learner you pick.")
        }
    }

    private var dangerSection: some View {
        Section {
            Button("Delete account", role: .destructive) {
                showingDeleteStep1 = true
            }
        } footer: {
            Text("Deletes the account and all progress from Ghar's server, and wipes this device's progress too. Your Ghar Premium purchase stays with your Apple ID.")
        }
    }

    // MARK: - Local wipe

    // The wipe lives on SyncEngine now (wipeLocalProgress) — the
    // learner switch, sign-out and delete-account flows all share it,
    // so a child switch can never again pour one learner's progress
    // into another (Gemini audit #1).
}
