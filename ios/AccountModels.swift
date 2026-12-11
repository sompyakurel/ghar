import Foundation

/// The accounts API lives on the production Fly backend — the SAME backend
/// the website signs into. Sync is meaningless against any other server:
/// a parent who signs in on the web must see the same children, XP and
/// unlock in the app. (Phase 4.)
enum GharServer {
    static let baseURL = URL(string: "https://backend-patient-wave-3724.fly.dev")!
}

/// One learner profile, as the server reports it in /me and the sign-in
/// payload. First name only — never a full name, never a photo.
struct ServerChild: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let xp: Int
    let quizFreeUsed: Int
}

/// POST /accounts/verify-code (and /verify) return this: a 30-day session
/// plus the family's children.
struct SessionPayload: Codable {
    let sessionToken: String
    let email: String
    let unlocked: Bool?
    let children: [ServerChild]
}

/// GET /accounts/me — who I am, the effective unlock, and the per-rail
/// breakdown. `unlocked` is the effective flag (either rail); the two
/// `unlocked_*` fields say which rail granted it.
struct ParentMe: Codable {
    let email: String
    let unlocked: Bool
    let unlockedStripe: Bool
    let unlockedApple: Bool
    let unlockedAt: Double?
    let appleUnlockedAt: Double?
    let digestOptIn: Bool
    let children: [ServerChild]
}

/// The server's error body: {"detail": "..."} — the detail is already
/// written for a parent to read ("Code expired or incorrect").
struct APIErrorBody: Codable {
    let detail: String?
}
