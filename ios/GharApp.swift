import SwiftUI
import AVFoundation

@main
struct GharApp: App {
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
                // Foreground sync (Gemini audit #3): the launch task
                // above is the only sync that used to run, so an app
                // left in memory never pushed progress to the server
                // until a cold restart. Coming back to the foreground
                // now syncs, so a deck finished on the phone shows on
                // the website minutes later, not tomorrow.
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task { await sync.syncNow() }
                    }
                }
        }
    }
}
