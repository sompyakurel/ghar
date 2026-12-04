import SwiftUI
#if canImport(RiveRuntime)
import RiveRuntime
#endif

/// A handle the parent keeps so it can fire Bhunte's Rive triggers
/// from anywhere — unlock, trick learned, roaming. The Rive view
/// wires these closures to its RiveViewModel when it appears.
/// When Rive isn't in the build, the closures are harmless no-ops.
final class BhunteRiveDriver: ObservableObject {
    var celebrate: () -> Void = {}
    var pet: () -> Void = {}
    var setWalk: (Bool) -> Void = { _ in }
}

/// Bhunte the dog as a live Rive animation.
///
/// Loads the .riv for the dog's stage — puppy (0), bhunte/Young (1),
/// grownup/Big (2+) — with the "Pet" state machine, triggers
/// celebrate/pet, boolean walk. Same files and same state machine
/// the website uses (assets/rive/*.riv, bhunte-rive.js).
///
/// The Rive package is optional: when RiveRuntime isn't in the
/// build (package not added yet), this falls back to the drawn
/// SpriteDogView, so the dog never vanishes and the app still
/// compiles. Add the Rive package (File → Add Package Dependencies →
/// https://github.com/rive-app/rive-ios) and the live dog appears.
///
/// The parent must key this view by stage — `.id(stage)` — so a
/// level-up rebuilds it with the new .riv file (the RiveViewModel
/// loads its file once, at creation).
struct RiveBhunteView: View {
    let stage: Int
    let driver: BhunteRiveDriver
    let onTap: (() -> Void)?

    var body: some View {
#if canImport(RiveRuntime)
        RiveBhunteInner(stage: stage, driver: driver, onTap: onTap)
#else
        SpriteDogView(pose: .idle, stage: stage)
            .onTapGesture { onTap?() }
#endif
    }
}

#if canImport(RiveRuntime)
/// The live Rive dog. Kept separate so the file compiles cleanly
/// with or without the Rive package.
private struct RiveBhunteInner: View {
    let stage: Int
    let driver: BhunteRiveDriver
    let onTap: (() -> Void)?

    @StateObject private var rive: RiveViewModel

    init(stage: Int, driver: BhunteRiveDriver, onTap: (() -> Void)? = nil) {
        self.stage = stage
        self.driver = driver
        self.onTap = onTap
        let file = Self.rivFileName(for: stage)
        _rive = StateObject(wrappedValue: RiveViewModel(fileName: file, stateMachineName: "Pet"))
    }

    /// Stage → .riv file, matching the website's My Ghar swap
    /// (puppy.riv / bhunte.riv / grownup.riv).
    static func rivFileName(for stage: Int) -> String {
        stage >= 2 ? "grownup" : stage == 1 ? "bhunte" : "puppy"
    }

    var body: some View {
        rive.view()
            .onAppear {
                // Wire the parent's handle to this view model.
                driver.pet = { rive.triggerInput("pet") }
                driver.celebrate = { rive.triggerInput("celebrate") }
                driver.setWalk = { on in rive.setInput("walk", value: on) }
            }
            .onTapGesture {
                rive.triggerInput("pet")
                onTap?()
            }
    }
}
#endif
