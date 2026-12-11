import SwiftUI
#if canImport(RiveRuntime)
import RiveRuntime
#endif

/// A handle the parent keeps so it can fire Bhunte's Rive triggers
/// from anywhere — unlock, trick learned, roaming, sleep, feed.
/// The Rive view wires these closures to its RiveViewModel when it appears.
/// When Rive isn't in the build, the closures are harmless no-ops.
final class BhunteRiveDriver: ObservableObject {
    fileprivate var ownerID: ObjectIdentifier?
    var celebrate: () -> Void = {}
    var pet: () -> Void = {}
    var eat: () -> Void = {}
    var setWalk: (Bool) -> Void = { _ in }
    var setSleep: (Bool) -> Void = { _ in }
}

/// Bhunte the dog as a live 3D skinned Rive animation.
///
/// Loads the .riv for the dog's stage — puppy (0), bhunte/Young (1),
/// grownup/Big (2+) — with the "Pet" state machine, triggers
/// celebrate/pet/eat, booleans walk/sleep. Same 3D rigs and same state
/// machine the website uses (assets/rive/*.riv, bhunte-rive.js).
///
/// The Rive package is optional: when RiveRuntime isn't in the
/// build (package not added yet), this falls back to the 3D static
/// SpriteDogView, so the dog never vanishes and the app still
/// compiles.
///
/// The parent must key this view by stage — `.id(stage)` — so a
/// level-up rebuilds it with the new .riv file (the RiveViewModel
/// loads its file once, at creation).
struct RiveBhunteView: View {
    let stage: Int
    let driver: BhunteRiveDriver
    var autoCelebrateOnAppear: Bool = false
    let onTap: (() -> Void)?

    var body: some View {
#if canImport(RiveRuntime)
        RiveBhunteInner(
            stage: stage,
            driver: driver,
            autoCelebrateOnAppear: autoCelebrateOnAppear,
            onTap: onTap
        )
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
    let autoCelebrateOnAppear: Bool
    let onTap: (() -> Void)?

    @StateObject private var rive: RiveViewModel

    init(
        stage: Int,
        driver: BhunteRiveDriver,
        autoCelebrateOnAppear: Bool = false,
        onTap: (() -> Void)? = nil
    ) {
        self.stage = stage
        self.driver = driver
        self.autoCelebrateOnAppear = autoCelebrateOnAppear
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
                let model = rive
                let id = ObjectIdentifier(model)
                driver.ownerID = id
                // Resume if SwiftUI kept the RiveViewModel alive across a
                // tab switch after onDisappear paused it.
                model.play()
                // Wire the parent's handle weakly so swapping/hiding Rive
                // never retains old RiveViewModels.
                driver.pet = { [weak model] in model?.triggerInput("pet") }
                driver.celebrate = { [weak model] in model?.triggerInput("celebrate") }
                driver.eat = { [weak model] in model?.triggerInput("eat") }
                driver.setWalk = { [weak model] on in model?.setInput("walk", value: on) }
                driver.setSleep = { [weak model] on in model?.setInput("sleep", value: on) }
                if autoCelebrateOnAppear {
                    model.triggerInput("celebrate")
                }
            }
            .onDisappear {
                rive.pause()
                if driver.ownerID == ObjectIdentifier(rive) {
                    driver.ownerID = nil
                    driver.pet = {}
                    driver.celebrate = {}
                    driver.eat = {}
                    driver.setWalk = { _ in }
                    driver.setSleep = { _ in }
                }
            }
            .onTapGesture {
                rive.triggerInput("pet")
                onTap?()
            }
    }
}
#endif
