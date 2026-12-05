import SwiftUI
import AVFoundation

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
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(auth)
                .environmentObject(sync)
                .task {
                    // If a session token is stored, validate it and
                    // restore the parent — otherwise the app opens
                    // signed out, exactly as before accounts existed.
                    await auth.restoreSession()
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
                    if phase == .active || phase == .background {
                        Task { await sync.syncNow() }
                    }
                }
        }
    }
}
