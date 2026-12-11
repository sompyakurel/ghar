import Foundation

/// Parent sign-in for the app, code-only (D4: no magic link in the app —
/// the link stays web-only). Owns the session token (Keychain) and the
/// signed-in parent state. No UI in this file — views observe the
/// published state and present their own screens.
///
/// Flow: parent enters an email -> POST /accounts/request-link sends a
/// 6-digit code by email (10 minutes, single-use) -> POST
/// /accounts/verify-code exchanges it for a 30-day session. The server
/// creates the parent row on the first request, so sign-up and sign-in
/// are the same step. (Phase 4.)
@MainActor
final class AuthService: ObservableObject {
    static let shared = AuthService()

    @Published private(set) var isSignedIn = false
    @Published private(set) var email: String?
    @Published private(set) var children: [ServerChild] = []
    /// True once /me (or sign-in) has actually delivered the learner
    /// list. restoreSession flips isSignedIn before the network
    /// round-trip, so without this the home screen briefly claims a
    /// returning family has no learners.
    @Published private(set) var sessionLoaded = false
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?

    private init() {}

    // MARK: - Code flow

    /// Ask for a 6-digit code. The server always answers ok — it never
    /// reveals whether the email is registered. Check the inbox for the code.
    func requestCode(email: String) async -> Bool {
        isLoading = true
        defer { isLoading = false }
        do {
            _ = try await jsonRequest(
                path: "/accounts/request-link",
                method: "POST",
                fields: ["email": email],
                authorized: false
            )
            return true
        } catch {
            errorMessage = (error as? AuthError)?.message ?? AuthError.network.message
            return false
        }
    }

    /// Exchange the code for a session. Single-use, 10 minutes, max 5
    /// wrong guesses per code — after that the code dies and a fresh one
    /// must be requested.
    func verifyCode(email: String, code: String) async -> Bool {
        isLoading = true
        defer { isLoading = false }
        do {
            let data = try await jsonRequest(
                path: "/accounts/verify-code",
                method: "POST",
                fields: ["email": email, "code": code],
                authorized: false
            )
            let payload = try decode(SessionPayload.self, from: data)
            // The token MUST persist — if this save fails the parent
            // looks signed in now but is signed out on the next launch.
            // Surface it instead of silently pretending it worked.
            guard KeychainStore.saveSessionToken(payload.sessionToken) else {
                errorMessage = "Couldn't save the sign-in on this device. Try again."
                return false
            }
            applySession(email: payload.email, children: payload.children)
            if payload.unlocked == true {
                PremiumManager.shared.isUnlocked = true
            }
            // Pull full /me state immediately so server-side Premium unlocks
            // (Stripe web purchases & App Store Review demo account) take effect
            // right away without requiring an app restart.
            _ = await refreshMe()
            return true
        } catch {
            errorMessage = (error as? AuthError)?.message ?? AuthError.network.message
            return false
        }
    }

    // MARK: - Session

    /// On launch: if a token is stored, validate it against /me. A dead
    /// token (signed out elsewhere, account deleted) signs out quietly.
    func restoreSession() async {
        guard KeychainStore.loadSessionToken() != nil else {
            isSignedIn = false
            return
        }
        // A stored token means signed in — say so now, before the network
        // round-trip, so a slow or flaky launch can't leave the parent
        // looking signed out (and strand the sync). refreshMe() confirms
        // it against /me and clears it only if the server says it's dead.
        isSignedIn = true
        _ = await refreshMe()
    }

    /// Refresh the parent state from /me. Returns false when the session
    /// is dead (token cleared, signed out).
    @discardableResult
    func refreshMe() async -> Bool {
        do {
            let data = try await request(
                path: "/accounts/me",
                method: "GET",
                jsonBody: nil,
                authorized: true
            )
            let me = try decode(ParentMe.self, from: data)
            applySession(email: me.email, children: me.children)
            // 1.1: either rail unlocked = unlocked everywhere after
            // sign-in. A family that bought on the website (Stripe) must
            // not stay locked in the app waiting for a StoreKit receipt.
            //
            // The reverse also holds (Gemini audit #2): a Stripe refund
            // sets me.unlocked false, and the app must clear the flag —
            // but only when the Apple ID does NOT own the purchase.
            // A StoreKit entitlement the server doesn't know about yet
            // must never be wiped by a stale /me, so the false branch
            // checks StoreKit before clearing.
            if me.unlocked {
                PremiumManager.shared.isUnlocked = true
            } else {
                #if DEBUG
                // DEBUG TestFlight builds auto-unlock in
                // PremiumManager.init() so testers never hit a lock.
                // That flag is not a StoreKit entitlement, so a server
                // 'unlocked: false' must not wipe it — a tester who
                // hasn't bought in sandbox yet has no entitlement for
                // hasAppleEntitlement() to find (Gemini audit follow-up).
                if !PremiumManager.isTestFlight {
                    PremiumManager.shared.isUnlocked = await PremiumManager.shared.hasAppleEntitlement()
                }
                #else
                PremiumManager.shared.isUnlocked = await PremiumManager.shared.hasAppleEntitlement()
                #endif
            }
            return true
        } catch {
            if let authError = error as? AuthError, case .unauthorized = authError {
                clearLocalSession()
                await resetPremiumToDeviceEntitlement()
            }
            return false
        }
    }

    /// StoreKit just told us the Apple purchase was refunded/revoked.
    /// The Apple rail is off NOW, even if Apple's server notification
    /// has not reached our backend yet, so do not trust /me's effective
    /// unlock here — Premium survives only if Stripe was paid separately.
    func refreshPremiumAfterAppleRevocation() async {
        do {
            let data = try await request(path: "/accounts/me", method: "GET",
                                         jsonBody: nil, authorized: true)
            let me = try decode(ParentMe.self, from: data)
            PremiumManager.shared.isUnlocked = me.unlockedStripe
        } catch {
            // Apple is known revoked and Stripe cannot be proven right
            // now. Lock until a later /me can restore a Stripe purchase.
            PremiumManager.shared.isUnlocked = false
        }
    }

    /// Sign out: delete the session server-side, then drop the local
    /// token and state either way — signing out must never strand the
    /// parent signed in because the network hiccuped.
    func signOut() async {
        if KeychainStore.loadSessionToken() != nil {
            _ = try? await request(
                path: "/accounts/sign-out",
                method: "POST",
                jsonBody: nil,
                authorized: true
            )
        }
        clearLocalSession()
        await resetPremiumToDeviceEntitlement()
    }

    /// Delete the whole parent account server-side (DELETE /accounts/me):
    /// children, progress, sessions, links, board rows — everything the
    /// server holds for this family. Returns {"ok": true}.
    ///
    /// This deletes the ACCOUNT and its progress, not the purchase: the
    /// $7.99 unlock belongs to the Apple ID, so signing in again and
    /// restoring it brings the unlock back. The caller wipes the local
    /// progress (UserDefaults) and says so in the confirm screen.
    func deleteAccount() async -> Bool {
        isLoading = true
        defer { isLoading = false }
        do {
            _ = try await request(
                path: "/accounts/me",
                method: "DELETE",
                jsonBody: nil,
                authorized: true
            )
            clearLocalSession()
            await resetPremiumToDeviceEntitlement()
            return true
        } catch {
            errorMessage = (error as? AuthError)?.message ?? AuthError.network.message
            return false
        }
    }

    /// Add a learner profile (first name only, max 60 chars, max 20 per
    /// account). The server blocks profanity'd names.
    func createChild(name: String) async -> ServerChild? {
        isLoading = true
        defer { isLoading = false }
        do {
            let data = try await jsonRequest(
                path: "/accounts/children",
                method: "POST",
                fields: ["name": name],
                authorized: true
            )
            let child = try decode(ServerChild.self, from: data)
            children.append(child)
            return child
        } catch {
            errorMessage = (error as? AuthError)?.message ?? AuthError.network.message
            return nil
        }
    }

    // MARK: - Requests (shared with SyncEngine)

    /// One authorized JSON request against the accounts API. SyncEngine
    /// calls this for the per-child sync endpoints — same base URL, same
    /// Bearer token, same error mapping.
    func authorizedData(path: String, method: String, jsonBody: Data?) async throws -> Data {
        try await request(path: path, method: method, jsonBody: jsonBody, authorized: true)
    }

    // MARK: - Internals

    private func applySession(email: String, children: [ServerChild]) {
        self.email = email
        self.children = children
        sessionLoaded = true
        isSignedIn = true
        // Streak reminders + duel-game notifications: if the parent has
        // either on and iOS already gave us a token, send it now that
        // we're signed in. No-ops when both are off or the token is
        // already registered. The game opt-in is also synced from the
        // server so the toggle matches across devices.
        Task {
            await PushManager.shared.syncGamePref()
            await PushManager.shared.registerIfNeeded()
        }
        // Default to the only learner: when a family has exactly one
        // child, make them the active learner right at sign-in, so the
        // kid lands straight on Play without having to tap the picker.
        // 'Add learner' stays in the sign-in screen and the Parent
        // Dashboard for families who want more kids, and the picker
        // still appears when there are 2+ learners to choose between.
        // The switch runs the normal merge, so local progress from
        // before sign-in still lands in this child's server record.
        if children.count == 1 {
            let only = children[0]
            let current = UserDefaults.standard.string(forKey: "ghar.account.childId") ?? ""
            if current != only.id {
                Task {
                    await SyncEngine.shared.switchToChild(childId: only.id, name: only.name)
                }
            }
        }
    }

    private func resetPremiumToDeviceEntitlement() async {
        #if DEBUG
        if PremiumManager.isTestFlight { return }
        #endif
        PremiumManager.shared.isUnlocked = await PremiumManager.shared.hasAppleEntitlement()
    }

    private func clearLocalSession() {
        KeychainStore.deleteSessionToken()
        isSignedIn = false
        sessionLoaded = false
        email = nil
        children = []
        // Streak reminders: clear the token registration + opt-in so
        // the next parent on a shared device starts clean and must
        // opt in themselves.
        PushManager.shared.resetForSignOut()
    }

    private func jsonRequest(
        path: String,
        method: String,
        fields: [String: String],
        authorized: Bool
    ) async throws -> Data {
        let data = try JSONEncoder().encode(fields)
        return try await request(path: path, method: method, jsonBody: data, authorized: authorized)
    }

    private func request(
        path: String,
        method: String,
        jsonBody: Data?,
        authorized: Bool
    ) async throws -> Data {
        // NOTE: appendingPathComponent percent-encodes a "/" inside one
        // call (see GharAPI.fetchPack) — build the URL by string so
        // "/accounts/me" stays a path, not "%2Faccounts%2Fme".
        guard let url = URL(string: GharServer.baseURL.absoluteString + path) else {
            throw AuthError.network
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if authorized {
            guard let token = KeychainStore.loadSessionToken() else {
                throw AuthError.unauthorized(nil)
            }
            urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        urlRequest.httpBody = jsonBody

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: urlRequest)
        } catch {
            throw AuthError.network
        }
        guard let http = response as? HTTPURLResponse else {
            throw AuthError.network
        }
        switch http.statusCode {
        case 200...299:
            return data
        case 401:
            // Any 401 on an authorized request means the session token is
            // dead/revoked — clear local session so the UI doesn't stay
            // stuck in a broken signed-in state.
            if authorized { clearLocalSession() }
            // 401 carries the server's own words ("Code expired or
            // incorrect" for a bad code, "Missing session token" for a
            // dead session) — keep them, they name the problem.
            throw AuthError.unauthorized(detail(from: data))
        case 422, 429:
            throw AuthError.server(detail(from: data) ?? defaultMessage(for: http.statusCode))
        default:
            throw AuthError.server(detail(from: data) ?? "Something went wrong. Try again.")
        }
    }

    private func defaultMessage(for status: Int) -> String {
        status == 429
            ? "Too many tries — wait a bit and try again."
            : "Something went wrong. Try again."
    }

    private func detail(from data: Data) -> String? {
        try? JSONDecoder().decode(APIErrorBody.self, from: data).detail
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: data)
    }
}

/// Errors with a message already written for a parent to read.
enum AuthError: Error, Equatable {
    /// 401 — the server's own detail when it has one ("Code expired or
    /// incorrect", "Missing session token"), else the generic line.
    case unauthorized(String?)
    case network
    case server(String)

    var message: String {
        switch self {
        case .unauthorized(let detail):
            return detail ?? "Your sign-in expired. Sign in again."
        case .network:
            return "Couldn't reach the server. Check your connection and try again."
        case .server(let detail):
            return detail
        }
    }
}
