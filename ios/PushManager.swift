import Foundation
import UIKit
import UserNotifications

/// Streak reminders + duel-game notifications (2026-12-04): owns the
/// APNs device token and the parent's opt-ins. The server sends a 7 PM
/// streak reminder when a child's streak is at risk, and a duel-game
/// push (challenge / your-turn / result) when a friend plays. The token
/// is keyed to the parent, never to a child, and the parent controls
/// each kind separately from the Parent Dashboard (never on first
/// launch). The token is registered while EITHER toggle is on, and
/// only deleted from the server when BOTH are off.
///
/// The token only exists on a real device. The simulator never gets
/// one (iOS calls didFailToRegister there), so end-to-end testing needs
/// a TestFlight build on a real phone.
@MainActor
final class PushManager: ObservableObject {
    static let shared = PushManager()

    /// The parent's opt-in for streak reminders. Off by default —
    /// nothing is sent until the parent turns it on in the Parent
    /// Dashboard.
    @Published private(set) var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey) }
    }

    /// The parent's opt-in for duel-game pushes (challenge / your-turn
    /// / result). Off by default, separate from streak reminders — a
    /// parent who wants streaks but not game pings (or the reverse)
    /// gets exactly what they asked for. Mirrored to the server
    /// (parent_prefs.game_notify) so the server only sends what was
    /// opted into. Defaults ON when notifications are already allowed
    /// and the parent never chose (see defaultGameNotificationsIfAllowed).
    @Published private(set) var isGameEnabled: Bool {
        didSet { UserDefaults.standard.set(isGameEnabled, forKey: Self.gameEnabledKey) }
    }

    /// Whether the parent ever explicitly set the game toggle (on or
    /// off). The default-ON rule only applies while this is false — an
    /// explicit off is always respected, never overridden.
    private var gameExplicit: Bool {
        get { UserDefaults.standard.bool(forKey: Self.gameExplicitKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.gameExplicitKey) }
    }

    /// The game to open when the parent taps a duel-game notification.
    /// Set by the AppDelegate from the notification's game_id, read by
    /// the Friend Games hub, cleared after opening.
    @Published var pendingGameId: String?

    /// Which child the pending game belongs to, from the notification's
    /// child_id. A parent with two children on one device may have Child
    /// B active when Child A is challenged — the hub uses this to switch
    /// to the right child before opening the game, instead of finding
    /// nothing and leaving the pending id stuck forever.
    @Published var pendingChildId: String?

    /// The last token successfully registered with the server, so a
    /// sign-in/restore doesn't re-POST the same token every launch.
    private var registeredToken: String? {
        get { UserDefaults.standard.string(forKey: Self.registeredKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.registeredKey) }
    }

    /// The current device token, as handed over by the AppDelegate.
    private var deviceToken: String? {
        get { UserDefaults.standard.string(forKey: Self.tokenKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.tokenKey) }
    }

    /// A DELETE that failed when the parent toggled off (e.g. the phone
    /// was offline). Retried on the next sign-in so the server doesn't
    /// keep sending reminders the parent turned off.
    private var pendingUnregister: Bool {
        get { UserDefaults.standard.bool(forKey: Self.pendingUnregisterKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.pendingUnregisterKey) }
    }

    private static let enabledKey = "ghar.push.remindersEnabled"
    private static let gameEnabledKey = "ghar.push.gameEnabled"
    private static let gameExplicitKey = "ghar.push.gameExplicit"
    private static let tokenKey = "ghar.push.deviceToken"
    private static let registeredKey = "ghar.push.registeredToken"
    private static let pendingUnregisterKey = "ghar.push.pendingUnregister"

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        isGameEnabled = UserDefaults.standard.bool(forKey: Self.gameEnabledKey)
    }

    /// The sandbox flag: Xcode debug builds use the APNs sandbox,
    /// TestFlight and the App Store use production. (The .p8 key works
    /// for both — the endpoint decides, not the key.)
    private var isSandbox: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// Called by the AppDelegate when iOS hands over a device token.
    /// Stores it, and registers it if the parent is signed in and has
    /// reminders on.
    func setDeviceToken(_ hex: String) {
        deviceToken = hex
        Task { await registerIfNeeded() }
    }

    /// Send the stored token to the server, but only when the parent is
    /// signed in, has EITHER notification kind on, and the token hasn't
    /// already been registered. Safe to call on every sign-in/restore.
    /// The token is shared by both kinds — it is registered while
    /// either toggle is on, and only removed when both are off.
    func registerIfNeeded() async {
        // Retry a DELETE that failed when the parent toggled off (e.g.
        // offline). Only while BOTH kinds are still off — if either
        // was turned back on, the POST below re-registers the token
        // and the pending DELETE is moot.
        if pendingUnregister {
            if isEnabled || isGameEnabled {
                pendingUnregister = false
            } else if let token = deviceToken {
                do {
                    _ = try await AuthService.shared.authorizedData(path: "/accounts/device-token?token=\(token)", method: "DELETE", jsonBody: nil)
                    pendingUnregister = false
                } catch {
                    return
                }
            }
        }
        guard isEnabled || isGameEnabled, AuthService.shared.isSignedIn, let token = deviceToken else { return }
        guard token != registeredToken else { return }
        do {
            let body = try JSONEncoder().encode(DeviceTokenBody(token: token, sandbox: isSandbox))
            _ = try await AuthService.shared.authorizedData(path: "/accounts/device-token", method: "POST", jsonBody: body)
            registeredToken = token
        } catch {
            // A failed registration is not fatal — the next sign-in or
            // toggle will retry. Don't surface it to the parent.
        }
    }

    /// Turn reminders on: ask the system for notification permission,
    /// then register for remote notifications and send the token.
    /// Returns false when permission was denied (the caller shows the
    /// Settings note and leaves the toggle off). Granting permission
    /// also defaults game notifications on (see
    /// defaultGameNotificationsIfAllowed) — the parent allowed
    /// notifications, so game pushes are on unless they turn them off.
    func enable() async -> Bool {
        let granted = await requestPermission()
        guard granted else { return false }
        isEnabled = true
        UIApplication.shared.registerForRemoteNotifications()
        await registerIfNeeded()
        await defaultGameNotificationsIfAllowed()
        return true
    }

    /// Default game notifications ON when the parent already allowed
    /// notifications. Only applies while the parent never explicitly
    /// set the game toggle (gameExplicit is false) — an explicit off
    /// is always respected. Called when permission is first granted
    /// (streak enable) and when the game pref syncs on sign-in, so a
    /// parent who allowed notifications gets game pushes without having
    /// to find a second toggle. No-ops when permission isn't granted
    /// or the game toggle was already chosen.
    func defaultGameNotificationsIfAllowed() async {
        guard !gameExplicit, !isGameEnabled else { return }
        let status = await authorizationStatus()
        guard status == .authorized || status == .provisional || status == .ephemeral else { return }
        do {
            let body = try JSONEncoder().encode(GameNotifyBody(enabled: true))
            _ = try await AuthService.shared.authorizedData(path: "/accounts/game-notifications", method: "POST", jsonBody: body)
        } catch {
            return
        }
        isGameEnabled = true
        UIApplication.shared.registerForRemoteNotifications()
        await registerIfNeeded()
    }

    /// Turn reminders off: tell the server to forget just this device,
    /// and clear the local flag — but only when game notifications are
    /// off too. The token is shared by both kinds, so while game
    /// notifications are still on the token stays registered for them.
    /// The app stays registered for remote notifications — the token is
    /// just no longer on the server. A bare DELETE would forget every
    /// device the parent owns, so the token goes in the query. If the
    /// DELETE fails (e.g. offline), the retry flag is set so the next
    /// sign-in finishes the job — otherwise reminders would keep
    /// arriving after opt-out.
    func disable() async {
        isEnabled = false
        guard !isGameEnabled else { return }
        registeredToken = nil
        if let token = deviceToken {
            do {
                _ = try await AuthService.shared.authorizedData(path: "/accounts/device-token?token=\(token)", method: "DELETE", jsonBody: nil)
            } catch {
                pendingUnregister = true
            }
        }
    }

    /// Turn duel-game notifications on: ask the system for permission,
    /// tell the server this parent opted in, then register for remote
    /// notifications and send the token. Returns false when permission
    /// was denied (the caller shows the Settings note and leaves the
    /// toggle off). The server flag is set first so a token registered
    /// a moment later is already gated correctly.
    func enableGame() async -> Bool {
        let granted = await requestPermission()
        guard granted else { return false }
        do {
            let body = try JSONEncoder().encode(GameNotifyBody(enabled: true))
            _ = try await AuthService.shared.authorizedData(path: "/accounts/game-notifications", method: "POST", jsonBody: body)
        } catch {
            return false
        }
        gameExplicit = true
        isGameEnabled = true
        UIApplication.shared.registerForRemoteNotifications()
        await registerIfNeeded()
        return true
    }

    /// Turn duel-game notifications off: tell the server this parent
    /// opted out, then clear the local flag. The token is only deleted
    /// from the server when streak reminders are off too (shared
    /// token — see disable()).
    func disableGame() async {
        do {
            let body = try JSONEncoder().encode(GameNotifyBody(enabled: false))
            _ = try await AuthService.shared.authorizedData(path: "/accounts/game-notifications", method: "POST", jsonBody: body)
        } catch {
            // The server flag didn't clear — keep the toggle on so the
            // parent isn't told they're opted out when they're not.
            return
        }
        gameExplicit = true
        isGameEnabled = false
        guard !isEnabled else { return }
        registeredToken = nil
        if let token = deviceToken {
            do {
                _ = try await AuthService.shared.authorizedData(path: "/accounts/device-token?token=\(token)", method: "DELETE", jsonBody: nil)
            } catch {
                pendingUnregister = true
            }
        }
    }

    /// Read the server's game-notification opt-in so the toggle matches
    /// across devices. Called on sign-in/restore (the local flag is
    /// only a mirror). When the server never recorded a choice (set is
    /// false), the parent never chose — default game notifications ON
    /// if notifications are already allowed. No-ops when not signed in.
    func syncGamePref() async {
        guard AuthService.shared.isSignedIn else { return }
        do {
            let data = try await AuthService.shared.authorizedData(path: "/accounts/game-notifications", method: "GET", jsonBody: nil)
            let pref = try JSONDecoder().decode(GameNotifyResponse.self, from: data)
            if pref.set {
                isGameEnabled = pref.enabled
            } else {
                await defaultGameNotificationsIfAllowed()
            }
        } catch {
            // Keep the local flag — a failed sync must not flip the toggle.
        }
    }

    /// Clear all notification state on sign-out, so the next parent on
    /// a shared device starts clean: the token must be re-registered to
    /// them, and they must opt in themselves instead of inheriting the
    /// last parent's toggles. Sign-out deletes the parent's tokens
    /// server-side, so a pending unregister is moot. Do NOT call this
    /// from a learner switch (same parent) — only on sign-out.
    func resetForSignOut() {
        registeredToken = nil
        isEnabled = false
        isGameEnabled = false
        gameExplicit = false
        pendingUnregister = false
        pendingGameId = nil
        pendingChildId = nil
    }

    /// The system permission prompt. Parent-gated: only ever called
    /// from the Parent Dashboard toggle, never on first launch.
    private func requestPermission() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
    }

    /// The current system authorization status, for the dashboard to
    /// show the Settings note when the parent denied permission.
    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}

private struct DeviceTokenBody: Encodable {
    let token: String
    let sandbox: Bool
}

/// The game-notification opt-in, sent to and read from the server
/// (parent_prefs.game_notify). One shape for both directions.
private struct GameNotifyBody: Codable {
    let enabled: Bool
}

/// What GET /accounts/game-notifications returns. `set` says whether
/// the parent ever chose — false means 'never set', which the app
/// treats as 'default ON if notifications are allowed', not as off.
private struct GameNotifyResponse: Decodable {
    let enabled: Bool
    let set: Bool
}
