import UIKit
import UserNotifications

/// Receives the APNs device token from iOS and hands it to PushManager.
/// (SwiftUI has no AppDelegate of its own, so GharApp adapts this one.)
///
/// The simulator never gets a token — iOS calls didFailToRegister
/// there — so the streak reminder can only be proven end-to-end on a
/// real device (TestFlight), never in the simulator.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        // A streak reminder sets the icon badge to 1 — clear it whenever
        // the app comes to the front, so the red badge doesn't stick
        // after the parent has seen the reminder.
        Task { try? await UNUserNotificationCenter.current().setBadgeCount(0) }
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in PushManager.shared.setDeviceToken(hex) }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        // Push just won't arrive (no capability, no network, simulator).
        // Never crash on this — the app works fine without reminders.
        print("[push] failed to register for remote notifications: \(error.localizedDescription)")
    }

    /// Show the banner (with sound) even when the app is in the
    /// foreground, so a parent using the app still sees the reminder.
    /// This is the in-app pop-up for a duel-game push: if the player
    /// is already in the app, the banner slides down from the top;
    /// if they are not, iOS shows the same notification on the lock
    /// screen / Notification Center instead.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .badge]
    }

    /// The parent tapped a notification. A duel-game push carries a
    /// game_id — hand it to PushManager so the Friend Games hub opens
    /// that game. A streak reminder carries no game_id and just opens
    /// the app as normal.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        if let gameId = info["game_id"] as? String, !gameId.isEmpty {
            await MainActor.run { PushManager.shared.pendingGameId = gameId }
        }
    }
}
