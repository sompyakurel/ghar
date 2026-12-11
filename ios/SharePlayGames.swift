import Foundation
import SwiftUI
import GroupActivities

// MARK: - GroupActivities (SharePlay over FaceTime)

struct ChessSharePlayActivity: GroupActivity {
    static let activityIdentifier = "com.sompyakurel.Ghar.shareplay.chess"

    var metadata: GroupActivityMetadata {
        var meta = GroupActivityMetadata()
        meta.title = "Ghar Chess"
        meta.subtitle = "Play Chess live together over FaceTime"
        meta.type = .generic
        return meta
    }
}

struct BaghChalSharePlayActivity: GroupActivity {
    static let activityIdentifier = "com.sompyakurel.Ghar.shareplay.baghchal"

    var metadata: GroupActivityMetadata {
        var meta = GroupActivityMetadata()
        meta.title = "Ghar Bagh-Chal"
        meta.subtitle = "Play Tigers & Goats live over FaceTime"
        meta.type = .generic
        return meta
    }
}

struct ChessSharePlayMessage: Codable {
    let fen: String
    let isReset: Bool
}

struct BaghChalSharePlayMessage: Codable {
    let kind: String // "place" | "move" | "pass" | "reset"
    let r1: Int
    let c1: Int
    let r2: Int
    let c2: Int
}

// MARK: - App-level SharePlay routing

/// Listens for SharePlay sessions from app launch, not only after a
/// game screen opens. When Participant B taps Join in FaceTime, iOS
/// launches Ghar and delivers the session here; ContentView observes
/// `route` and presents the right game instead of stranding them on
/// Home. The managers are shared so the session the router accepted
/// is the same session the game view plays on.
@MainActor
final class SharePlayRouter: ObservableObject {
    static let shared = SharePlayRouter()

    enum Route: String, Identifiable {
        case chess
        case baghChal
        var id: String { rawValue }
    }

    @Published var route: Route?

    private init() {}

    func start() {
        ChessSharePlayManager.shared.listen()
        BaghChalSharePlayManager.shared.listen()
    }
}

// MARK: - Chess SharePlay Manager

@MainActor
final class ChessSharePlayManager: ObservableObject {
    static let shared = ChessSharePlayManager()

    @Published var isConnected = false
    @Published var infoMessage: String?

    private var session: GroupSession<ChessSharePlayActivity>?
    private var messenger: GroupSessionMessenger?
    private var sessionTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    private let groupState = GroupStateObserver()

    /// True while ChessSoloView is on screen. A session the player
    /// started from inside the game must not make the router present
    /// a second copy of it.
    var isGameVisible = false
    private var pendingRemotePosition: ChessSharePlayMessage?

    var onRemotePosition: ((String, Bool) -> Void)? {
        didSet {
            guard let handler = onRemotePosition,
                  let msg = pendingRemotePosition else { return }
            pendingRemotePosition = nil
            handler(msg.fen, msg.isReset)
        }
    }

    func listen() {
        guard sessionTask == nil else { return }
        sessionTask = Task {
            for await newSession in ChessSharePlayActivity.sessions() {
                configure(newSession)
            }
        }
    }

    func startSharePlay() {
        infoMessage = nil
        guard groupState.isEligibleForGroupSession else {
            infoMessage = "Start a FaceTime call with family first, then tap FaceTime SharePlay to play together live!"
            return
        }
        Task {
            do {
                _ = try await ChessSharePlayActivity().activate()
            } catch {
                infoMessage = "Couldn't start SharePlay right now. Make sure you're on FaceTime."
            }
        }
    }

    func sendPosition(fen: String, isReset: Bool = false) {
        guard let messenger else { return }
        let msg = ChessSharePlayMessage(fen: fen, isReset: isReset)
        Task { try? await messenger.send(msg) }
    }

    func leave() {
        receiveTask?.cancel()
        receiveTask = nil
        stateTask?.cancel()
        stateTask = nil
        session?.leave()
        session = nil
        messenger = nil
        pendingRemotePosition = nil
        isConnected = false
        if !isGameVisible && SharePlayRouter.shared.route == .chess {
            SharePlayRouter.shared.route = nil
        }
    }

    func teardown() {
        // The game screen is going away, but the app-level session
        // listener stays alive for the next FaceTime Join.
        isGameVisible = false
        onRemotePosition = nil
        leave()
    }

    private func configure(_ newSession: GroupSession<ChessSharePlayActivity>) {
        leave()
        session = newSession
        if !isGameVisible {
            SharePlayRouter.shared.route = .chess
        }
        let m = GroupSessionMessenger(session: newSession)
        messenger = m
        infoMessage = "Joining FaceTime SharePlay…"

        // Track the real session lifecycle — a FaceTime hang-up or iOS
        // invalidation must flip us back to disconnected.
        stateTask = Task { [weak self] in
            for await state in newSession.$state.values {
                guard let self, !Task.isCancelled else { return }
                switch state {
                case .joined:
                    self.isConnected = true
                    self.infoMessage = "📹 Connected on FaceTime SharePlay!"
                case .invalidated:
                    self.leave()
                    self.infoMessage = "SharePlay session ended."
                    return
                default:
                    break
                }
            }
        }

        receiveTask = Task {
            for await (msg, _) in m.messages(of: ChessSharePlayMessage.self) {
                if let handler = onRemotePosition {
                    handler(msg.fen, msg.isReset)
                } else {
                    // Join can deliver a move before the routed game
                    // view appears. Chess only needs the latest board.
                    pendingRemotePosition = msg
                }
            }
        }
        newSession.join()
    }
}

// MARK: - Bagh-Chal SharePlay Manager

@MainActor
final class BaghChalSharePlayManager: ObservableObject {
    static let shared = BaghChalSharePlayManager()

    @Published var isConnected = false
    @Published var infoMessage: String?

    private var session: GroupSession<BaghChalSharePlayActivity>?
    private var messenger: GroupSessionMessenger?
    private var sessionTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    private let groupState = GroupStateObserver()

    var isGameVisible = false
    private var pendingRemoteMessages: [BaghChalSharePlayMessage] = []

    var onRemoteMessage: ((BaghChalSharePlayMessage) -> Void)? {
        didSet {
            guard let handler = onRemoteMessage,
                  !pendingRemoteMessages.isEmpty else { return }
            let queued = pendingRemoteMessages
            pendingRemoteMessages = []
            for msg in queued { handler(msg) }
        }
    }

    func listen() {
        guard sessionTask == nil else { return }
        sessionTask = Task {
            for await newSession in BaghChalSharePlayActivity.sessions() {
                configure(newSession)
            }
        }
    }

    func startSharePlay() {
        infoMessage = nil
        guard groupState.isEligibleForGroupSession else {
            infoMessage = "Start a FaceTime call with family first, then tap FaceTime SharePlay to play Bagh-Chal live!"
            return
        }
        Task {
            do {
                _ = try await BaghChalSharePlayActivity().activate()
            } catch {
                infoMessage = "Couldn't start SharePlay right now. Make sure you're on FaceTime."
            }
        }
    }

    func send(_ msg: BaghChalSharePlayMessage) {
        guard let messenger else { return }
        Task { try? await messenger.send(msg) }
    }

    func leave() {
        receiveTask?.cancel()
        receiveTask = nil
        stateTask?.cancel()
        stateTask = nil
        session?.leave()
        session = nil
        messenger = nil
        pendingRemoteMessages = []
        isConnected = false
        if !isGameVisible && SharePlayRouter.shared.route == .baghChal {
            SharePlayRouter.shared.route = nil
        }
    }

    func teardown() {
        isGameVisible = false
        onRemoteMessage = nil
        leave()
    }

    private func configure(_ newSession: GroupSession<BaghChalSharePlayActivity>) {
        leave()
        session = newSession
        if !isGameVisible {
            SharePlayRouter.shared.route = .baghChal
        }
        let m = GroupSessionMessenger(session: newSession)
        messenger = m
        infoMessage = "Joining FaceTime SharePlay…"

        stateTask = Task { [weak self] in
            for await state in newSession.$state.values {
                guard let self, !Task.isCancelled else { return }
                switch state {
                case .joined:
                    self.isConnected = true
                    self.infoMessage = "📹 Connected on FaceTime SharePlay!"
                case .invalidated:
                    self.leave()
                    self.infoMessage = "SharePlay session ended."
                    return
                default:
                    break
                }
            }
        }

        receiveTask = Task {
            for await (msg, _) in m.messages(of: BaghChalSharePlayMessage.self) {
                if let handler = onRemoteMessage {
                    handler(msg)
                } else {
                    // Bagh-Chal moves are sequential, so keep every
                    // early message in order until the view appears.
                    pendingRemoteMessages.append(msg)
                }
            }
        }
        newSession.join()
    }
}
