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

// MARK: - Chess SharePlay Manager

@MainActor
final class ChessSharePlayManager: ObservableObject {
    @Published var isConnected = false
    @Published var infoMessage: String?

    private var session: GroupSession<ChessSharePlayActivity>?
    private var messenger: GroupSessionMessenger?
    private var sessionTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private let groupState = GroupStateObserver()

    var onRemotePosition: ((String, Bool) -> Void)?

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
        session?.leave()
        session = nil
        messenger = nil
        isConnected = false
    }

    func teardown() {
        leave()
        sessionTask?.cancel()
        sessionTask = nil
    }

    private func configure(_ newSession: GroupSession<ChessSharePlayActivity>) {
        leave()
        session = newSession
        let m = GroupSessionMessenger(session: newSession)
        messenger = m
        isConnected = true
        infoMessage = "📹 Connected on FaceTime SharePlay!"

        receiveTask = Task {
            for await (msg, _) in m.messages(of: ChessSharePlayMessage.self) {
                onRemotePosition?(msg.fen, msg.isReset)
            }
        }
        newSession.join()
    }
}

// MARK: - Bagh-Chal SharePlay Manager

@MainActor
final class BaghChalSharePlayManager: ObservableObject {
    @Published var isConnected = false
    @Published var infoMessage: String?

    private var session: GroupSession<BaghChalSharePlayActivity>?
    private var messenger: GroupSessionMessenger?
    private var sessionTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private let groupState = GroupStateObserver()

    var onRemoteMessage: ((BaghChalSharePlayMessage) -> Void)?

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
        session?.leave()
        session = nil
        messenger = nil
        isConnected = false
    }

    func teardown() {
        leave()
        sessionTask?.cancel()
        sessionTask = nil
    }

    private func configure(_ newSession: GroupSession<BaghChalSharePlayActivity>) {
        leave()
        session = newSession
        let m = GroupSessionMessenger(session: newSession)
        messenger = m
        isConnected = true
        infoMessage = "📹 Connected on FaceTime SharePlay!"

        receiveTask = Task {
            for await (msg, _) in m.messages(of: BaghChalSharePlayMessage.self) {
                onRemoteMessage?(msg)
            }
        }
        newSession.join()
    }
}
