import SwiftUI
import AVFoundation
import UserNotifications

@main
struct GharApp: App {
    // Push notifications (streak reminders): the AppDelegate receives
    // the APNs device token and hands it to PushManager.
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    // Parent sign-in state, shared with every view (Phase 4).
    @StateObject private var auth = AuthService.shared
    // Progress sync for the active learner (Phase 4).
    @StateObject private var sync = SyncEngine.shared
    // Foreground/background state, for the foreground sync below.
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Playback mode: audio plays through the speaker even with the
        // mute switch on. (The recorder switches to .playAndRecord while
        // recording and switches back when done.) Without this, a real
        // iPhone stays silent — the simulator doesn't enforce it.
        // setActive can block — keep it off the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default)
            try? session.setActive(true)
            // Privacy hygiene: purge any temp voice files left behind if the
            // app was terminated mid-recording in Talk to Suga / Suga Mimic.
            let tmp = FileManager.default.temporaryDirectory
            if let items = try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
                for url in items where url.lastPathComponent.hasPrefix("speakcheck_")
                    || url.lastPathComponent.hasPrefix("suga-mimic-") {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(auth)
                .environmentObject(sync)
                .task {
                    // FaceTime Join can launch the app straight into a
                    // SharePlay session, so listen before anything else.
                    SharePlayRouter.shared.start()
                    // If a session token is stored, validate it and
                    // restore the parent — otherwise the app opens
                    // signed out, exactly as before accounts existed.
                    await auth.restoreSession()
                    // Ask for notification permission on app load
                    // (first launch only — no-ops once the parent has
                    // answered) and, when granted, turn BOTH kinds on:
                    // streak reminders and duel-game notifications.
                    // Runs after restoreSession so the server game flag
                    // can be posted in the same pass when signed in.
                    await PushManager.shared.requestOnLaunchIfNeeded()
                    // Sync FIRST: the active learner's progress (no-ops
                    // when signed out or when no learner is picked).
                    // It must not wait behind the StoreKit claim below —
                    // in the simulator the entitlement check can be slow
                    // and the streak/XP the board posts would stay stale
                    // (0) until the sync finally runs.
                    await sync.syncNow()
                    // A purchase made while signed out still links once
                    // the parent is back in (no-ops when signed out or
                    // when this Apple ID owns nothing).
                    await PremiumManager.shared.claimAppleUnlock()
                }
                // Foreground + background sync (Gemini audit #3 and
                // follow-up): the launch task above used to be the only
                // sync, so an app left in memory never pushed progress
                // until a cold restart. Coming back to the foreground
                // now syncs — and leaving for the background syncs too,
                // so a deck finished on the phone pushes before the
                // child locks the screen or switches to the laptop,
                // instead of waiting for the next reopen. The merge is
                // max-merge + idempotent pushes, so a background sync
                // cut short by iOS is harmless — the next sync retries.
                .onChange(of: scenePhase) { _, phase in
                    // A push sets the icon badge to 1 — clear it whenever
                    // the app comes to the front. This is the reliable
                    // spot under the SwiftUI scene lifecycle: the
                    // AppDelegate's applicationDidBecomeActive doesn't
                    // fire dependably when the app is driven by a
                    // WindowGroup, so the badge could stick after the
                    // parent had already seen the notification. (The
                    // AppDelegate also clears it; both are idempotent.)
                    if phase == .active {
                        WidgetSharedStore.syncFromApp()
                        Task { try? await UNUserNotificationCenter.current().setBadgeCount(0) }
                        // Default game notifications on when the app comes
                        // to the front — a parent who allowed notifications
                        // in Settings while the app was backgrounded
                        // otherwise wouldn't get the default-on until the
                        // next sign-in or dashboard scroll. No-ops when
                        // the parent already chose, when it's already on,
                        // or when permission isn't granted.
                        Task { await PushManager.shared.registerIfNeeded() }
                        Task { await PushManager.shared.defaultGameNotificationsIfAllowed() }
                        Task { await PushManager.shared.defaultStreakRemindersIfAllowed() }
                    }
                    if phase == .active {
                        Task {
                            // Refresh the account itself, not just progress:
                            // a learner added/deleted on another device, or
                            // a session that expired while backgrounded,
                            // otherwise stays stale until a cold launch —
                            // sync would keep failing silently against a
                            // child who no longer exists.
                            if KeychainStore.loadSessionToken() != nil {
                                _ = await auth.refreshMe()
                            }
                            await sync.syncNow()
                            await PremiumManager.shared.claimAppleUnlock()
                        }
                    } else if phase == .background {
                        WidgetSharedStore.syncFromApp()
                        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
                        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "GharBackgroundSync") {
                            UIApplication.shared.endBackgroundTask(bgTaskID)
                            bgTaskID = .invalid
                        }
                        Task {
                            await sync.syncNow()
                            if bgTaskID != .invalid {
                                UIApplication.shared.endBackgroundTask(bgTaskID)
                                bgTaskID = .invalid
                            }
                        }
                    }
                }
        }
    }
}
