import Foundation
import UIKit
import UserNotifications

/// Streak reminders (2026-12-04): owns the APNs device token and the
/// parent's opt-in. The server sends a 7 PM reminder to the parent's
/// phone when a child's streak is at risk — the token is keyed to the
/// parent, never to a child, and the parent controls it from the Parent
/// Dashboard (never on first launch).
///
/// The token only exists on a real device. The simulator never gets
/// one (iOS calls didFailToRegister there), so end-to-end testing needs
/// a TestFlight build on a real phone.
@MainActor
final class PushManager: ObservableObject {
    static let shared = PushManager()

    /// The parent's opt-in. Off by default — nothing is sent until the
    /// parent turns it on in the Parent Dashboard.
    @Published private(set) var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey) }
    }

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
    private static let tokenKey = "ghar.push.deviceToken"
    private static let registeredKey = "ghar.push.registeredToken"
    private static let pendingUnregisterKey = "ghar.push.pendingUnregister"

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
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
    /// signed in, has reminders on, and the token hasn't already been
    /// registered. Safe to call on every sign-in/restore.
    func registerIfNeeded() async {
        // Retry a DELETE that failed when the parent toggled off (e.g.
        // offline). Only while reminders are still off — if the parent
        // turned them back on, the POST below re-registers the token
        // and the pending DELETE is moot.
        if pendingUnregister {
            if isEnabled {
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
        guard isEnabled, AuthService.shared.isSignedIn, let token = deviceToken else { return }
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
    /// Settings note and leaves the toggle off).
    func enable() async -> Bool {
        let granted = await requestPermission()
        guard granted else { return false }
        isEnabled = true
        UIApplication.shared.registerForRemoteNotifications()
        await registerIfNeeded()
        return true
    }

    /// Turn reminders off: tell the server to forget just this device,
    /// and clear the local flag. The app stays registered for remote
    /// notifications — the token is just no longer on the server.
    /// A bare DELETE would forget every device the parent owns, so the
    /// token goes in the query. If the DELETE fails (e.g. offline),
    /// the retry flag is set so the next sign-in finishes the job —
    /// otherwise reminders would keep arriving after opt-out.
    func disable() async {
        isEnabled = false
        registeredToken = nil
        if let token = deviceToken {
            do {
                _ = try await AuthService.shared.authorizedData(path: "/accounts/device-token?token=\(token)", method: "DELETE", jsonBody: nil)
            } catch {
                pendingUnregister = true
            }
        }
    }

    /// Clear all reminder state on sign-out, so the next parent on a
    /// shared device starts clean: the token must be re-registered to
    /// them, and they must opt in themselves instead of inheriting the
    /// last parent's toggle. Sign-out deletes the parent's tokens
    /// server-side, so a pending unregister is moot. Do NOT call this
    /// from a learner switch (same parent) — only on sign-out.
    func resetForSignOut() {
        registeredToken = nil
        isEnabled = false
        pendingUnregister = false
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
