import SwiftUI
#if canImport(RiveRuntime)
import RiveRuntime
#endif

/// Imperative handle so My Ghar & Talk to Suga can drive Suga's animations
/// (tap chirp, talk wing-flap, banana eat, celebrate hop).
/// Works seamlessly with BOTH a bundled `suga.riv` Rive file (State Machine "Suga")
/// AND the built-in multi-pose 3D animated Suga (`suga` / `suga_3d_talk` / `suga_3d_eat`).
@MainActor
final class SugaRiveDriver: ObservableObject {
    enum ActivePose {
        case idle
        case talk
        case eat
        case celebrate
    }

    @Published fileprivate(set) var pose: ActivePose = .idle
    @Published fileprivate(set) var hopPulse = false

    fileprivate var ownerID: ObjectIdentifier?
    fileprivate var riveTap: () -> Void = {}
    fileprivate var riveTalk: () -> Void = {}
    fileprivate var riveEat: () -> Void = {}
    fileprivate var riveCelebrate: () -> Void = {}

    private var resetTask: Task<Void, Never>?

    func tap() {
        riveTap()
        pulseHop()
        setTemporaryPose(.talk, duration: 0.9)
    }

    func talk(duration: Double = 1.6) {
        riveTalk()
        pulseHop()
        setTemporaryPose(.talk, duration: duration)
    }

    func eat(duration: Double = 2.1) {
        riveEat()
        pulseHop()
        setTemporaryPose(.eat, duration: duration)
    }

    func celebrate(duration: Double = 1.9) {
        riveCelebrate()
        pulseHop()
        setTemporaryPose(.celebrate, duration: duration)
    }

    private func pulseHop() {
        hopPulse = true
        Task {
            try? await Task.sleep(nanoseconds: 260_000_000)
            self.hopPulse = false
        }
    }

    private func setTemporaryPose(_ next: ActivePose, duration: Double) {
        resetTask?.cancel()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
            pose = next
        }
        resetTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                self.pose = .idle
            }
        }
    }
}

/// Live 3D Suga the Parrot view.
/// - If `suga.riv` is present in the app bundle (State Machine `"Suga"` with
///   triggers `tap`, `talk`, `eat`, `celebrate`), renders the live Rive rig.
/// - Otherwise renders the multi-pose 3D Pixar Suga (`suga`, `suga_3d_talk`,
///   `suga_3d_eat`) with breathing sway, wing-flap talk bounce, and banana eat pose.
struct RiveSugaView: View {
    @ObservedObject var driver: SugaRiveDriver
    var onTap: (() -> Void)? = nil

    private var hasBundledRive: Bool {
        Bundle.main.url(forResource: "suga", withExtension: "riv") != nil
    }

    var body: some View {
#if canImport(RiveRuntime)
        if hasBundledRive {
            RiveSugaInner(driver: driver, onTap: onTap)
        } else {
            Animated3DSugaView(driver: driver, onTap: onTap)
        }
#else
        Animated3DSugaView(driver: driver, onTap: onTap)
#endif
    }
}

/// Multi-pose animated 3D Pixar Suga (used whenever `suga.riv` is absent).
/// Includes an autonomous idle life loop: natural blinking (with occasional
/// double-blinks), periodic excited wing flaps, and gentle breathing/sway.
private struct Animated3DSugaView: View {
    @ObservedObject var driver: SugaRiveDriver
    let onTap: (() -> Void)?

    @State private var breathing = false
    @State private var flutter = false
    @State private var isBlinking = false
    @State private var isIdleFlapping = false
    @State private var idleHeadTilt: Double = 0

    // Preload all 4 transparent poses once so blinking & wing-flapping have zero hitch.
    private static let cachedSprites: [String: UIImage] = {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("Content/images/myghar") else {
            return [:]
        }
        var out: [String: UIImage] = [:]
        for name in ["suga", "suga_3d_blink", "suga_3d_talk", "suga_3d_eat"] {
            if let ui = UIImage(contentsOfFile: dir.appendingPathComponent("\(name).png").path) {
                out[name] = ui
            }
        }
        return out
    }()

    private var activeSpriteName: String {
        switch driver.pose {
        case .eat:
            return "suga_3d_eat"
        case .talk, .celebrate:
            return "suga_3d_talk"
        case .idle:
            if isIdleFlapping { return "suga_3d_talk" }
            if isBlinking { return "suga_3d_blink" }
            return "suga"
        }
    }

    private var isFlappingNow: Bool {
        driver.pose == .talk || driver.pose == .celebrate || isIdleFlapping
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if let ui = Self.cachedSprites[activeSpriteName] ?? Self.cachedSprites["suga"] {
                SwiftUI.Image(uiImage: ui)
                    .resizable()
                    .scaledToFit()
            } else {
                Text("🦜").font(.system(size: 56))
            }
        }
        .scaleEffect(
            x: isFlappingNow ? (flutter ? 1.07 : 0.97) : (breathing ? 1.02 : 0.99),
            y: driver.hopPulse ? 1.10 : (isFlappingNow ? (flutter ? 1.04 : 0.98) : (breathing ? 1.03 : 0.98)),
            anchor: .bottom
        )
        .rotationEffect(
            .degrees(
                driver.pose == .eat ? (flutter ? -4.5 : 4.5) :
                isFlappingNow ? (flutter ? -5.5 : 5.5) :
                (idleHeadTilt + (breathing ? 1.6 : -1.6))
            ),
            anchor: .bottom
        )
        .offset(y: driver.hopPulse ? -6 : (isIdleFlapping ? (flutter ? -4 : -1) : (breathing ? -2.2 : 1.8)))
        .animation(.easeInOut(duration: 1.55).repeatForever(autoreverses: true), value: breathing)
        .animation(isFlappingNow || driver.pose == .eat ? .easeInOut(duration: 0.16).repeatForever(autoreverses: true) : .easeOut(duration: 0.15), value: flutter)
        .animation(.spring(response: 0.24, dampingFraction: 0.55), value: driver.hopPulse)
        .animation(.easeInOut(duration: 0.45), value: idleHeadTilt)
        .contentShape(Rectangle())
        .onTapGesture {
            driver.tap()
            onTap?()
        }
        .onAppear {
            breathing = true
            flutter = isFlappingNow || driver.pose == .eat
        }
        .onDisappear {
            breathing = false
            flutter = false
        }
        .onChange(of: isFlappingNow || driver.pose == .eat) { _, active in
            flutter = active
        }
        // Autonomous blink loop: natural 2.6–4.8s blinks (+ occasional cute double-blink).
        .task {
            while !Task.isCancelled {
                let waitNs = UInt64(Double.random(in: 2.6...4.8) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: waitNs)
                guard !Task.isCancelled else { break }
                guard driver.pose == .idle && !isIdleFlapping else { continue }
                isBlinking = true
                try? await Task.sleep(nanoseconds: 145_000_000)
                isBlinking = false
                if Int.random(in: 0..<4) == 0 {
                    try? await Task.sleep(nanoseconds: 130_000_000)
                    guard !Task.isCancelled, driver.pose == .idle, !isIdleFlapping else { continue }
                    isBlinking = true
                    try? await Task.sleep(nanoseconds: 135_000_000)
                    isBlinking = false
                }
            }
        }
        // Autonomous wing-flap & head-tilt loop: Suga periodically ruffles/flaps wings on his perch!
        .task {
            while !Task.isCancelled {
                let waitNs = UInt64(Double.random(in: 5.2...8.8) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: waitNs)
                guard !Task.isCancelled else { break }
                guard driver.pose == .idle else { continue }
                if Int.random(in: 0..<3) == 0 {
                    // Curious head tilt for ~1.8s
                    idleHeadTilt = Bool.random() ? 5.5 : -5.5
                    try? await Task.sleep(nanoseconds: 1_800_000_000)
                    idleHeadTilt = 0
                } else {
                    // Playful 2-beat wing flap on the perch
                    isBlinking = false
                    withAnimation(.easeOut(duration: 0.12)) { isIdleFlapping = true }
                    try? await Task.sleep(nanoseconds: 720_000_000)
                    withAnimation(.easeIn(duration: 0.16)) { isIdleFlapping = false }
                }
            }
        }
    }
}

#if canImport(RiveRuntime)
private struct RiveSugaInner: View {
    let driver: SugaRiveDriver
    let onTap: (() -> Void)?

    @StateObject private var rive: RiveViewModel

    init(driver: SugaRiveDriver, onTap: (() -> Void)? = nil) {
        self.driver = driver
        self.onTap = onTap
        _rive = StateObject(wrappedValue: RiveViewModel(fileName: "suga", stateMachineName: "Suga"))
    }

    var body: some View {
        rive.view()
            .onAppear {
                let model = rive
                driver.ownerID = ObjectIdentifier(model)
                model.play()
                driver.riveTap = { [weak model] in model?.triggerInput("tap") }
                driver.riveTalk = { [weak model] in model?.triggerInput("talk") }
                driver.riveEat = { [weak model] in model?.triggerInput("eat") }
                driver.riveCelebrate = { [weak model] in model?.triggerInput("celebrate") }
            }
            .onDisappear {
                rive.pause()
                if driver.ownerID == ObjectIdentifier(rive) {
                    driver.ownerID = nil
                    driver.riveTap = {}
                    driver.riveTalk = {}
                    driver.riveEat = {}
                    driver.riveCelebrate = {}
                }
            }
            .onTapGesture {
                rive.triggerInput("tap")
                onTap?()
            }
    }
}
#endif
