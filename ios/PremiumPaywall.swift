import SwiftUI
import StoreKit

/// The $7.99 one-time unlock, via StoreKit 2. No account, no login — the
/// purchase lives on the family's Apple ID. Apple handles payment, receipts,
/// and Restore Purchases. We collect nothing: COPPA-safe by construction.
///
/// - StoreKit 2 (iOS 15+) is async/await, no delegates.
/// - Non-consumable = buy once, keep forever.
/// - `Transaction.currentEntitlements` is checked at launch, so a reinstall
///   or a new device on the same Apple ID restores silently.
/// - Views gate on `@AppStorage("ghar.premium.unlocked")` (same key, same
///   pattern as `ghar.xp.total`) — when this manager flips it, every view
///   re-renders.
@MainActor
final class PremiumManager: ObservableObject {
    static let shared = PremiumManager()
    static let productID = "com.sompyakurel.Ghar.unlock_all"
    static let unlockedKey = "ghar.premium.unlocked"

    @AppStorage(unlockedKey) var isUnlocked = false
    @Published var product: Product?
    @Published var isPurchasing = false
    @Published var errorMessage: String?

    /// Keeps the Transaction.updates listener alive for the app's
    /// whole life (this manager is a singleton, so it never cancels).
    private var transactionListener: Task<Void, Never>?

    private init() {
        // TestFlight = testing: everything unlocked automatically so
        // testers never hit a lock. App Store builds use the real paywall.
        // DEBUG builds only: App Review installs carry a sandbox receipt
        // too, so in release builds this auto-unlock hid the purchase
        // from the reviewer (Guideline 2.1(b), Nov 2026).
#if DEBUG
        if Self.isTestFlight {
            isUnlocked = true
        }
#endif
        // Unlock the moment a transaction lands OUTSIDE the purchase
        // sheet — a parent approving Ask to Buy, a buy finished on
        // another device. Without this listener the app only learns
        // about those at the next cold launch (checkEntitlements),
        // and the compiler warns about exactly that gap.
        transactionListener = Task { [weak self] in
            for await result in Transaction.updates {
                guard case .verified(let t) = result,
                      t.productID == Self.productID else { continue }
                if t.revocationDate != nil {
                    await t.finish()
                    // Apple refund only revokes the Apple rail. A signed-in
                    // parent may still own Premium through Stripe, so let
                    // /me decide instead of clearing the flag outright.
                    if AuthService.shared.isSignedIn {
                        await AuthService.shared.refreshPremiumAfterAppleRevocation()
                    } else {
                        self?.isUnlocked = false
                    }
                } else {
                    self?.isUnlocked = true
                    await t.finish()
                    let jws = result.jwsRepresentation
                    Task { await self?.claim(jws: jws) }
                }
            }
        }
        Task { await loadProduct(); await checkEntitlements() }
    }

    /// True when running as a TestFlight build (sandbox receipt).
    static var isTestFlight: Bool {
        Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
    }

    func loadProduct() async {
        do {
            let products = try await Product.products(for: [Self.productID])
            product = products.first
        } catch {
            // Not in App Store Connect yet, or offline — paywall still
            // shows; purchase just waits for the product to load.
        }
    }

    /// If this Apple ID already owns the unlock, flip the flag silently.
    func checkEntitlements() async {
        var foundApple = false
        for await result in Transaction.currentEntitlements {
            guard case .verified(let t) = result,
                  t.productID == Self.productID,
                  t.revocationDate == nil else { continue }
            foundApple = true
            isUnlocked = true
            await claim(jws: result.jwsRepresentation)
            return
        }
        // A stored session token counts as signed in here, even if
        // AuthService.restoreSession() has not run yet. Otherwise this
        // launch check can race session restore and clear a Stripe/demo
        // unlock before /me has a chance to confirm it (and offline,
        // nothing would restore it). refreshMe() owns clearing the flag
        // for signed-in parents; sign-out/delete reset it explicitly.
        if !foundApple && !AuthService.shared.isSignedIn
            && KeychainStore.loadSessionToken() == nil {
            #if DEBUG
            if !Self.isTestFlight { isUnlocked = false }
            #else
            isUnlocked = false
            #endif
        }
    }

    /// True when this Apple ID currently owns the unlock through
    /// StoreKit (a live, unrevoked transaction). False when it does
    /// not. Used by AuthService.refreshMe: a Stripe refund sets the
    /// server's unlock to false, but the app must not clear the flag
    /// while the Apple ID still owns the purchase (Gemini audit #2).
    /// A revoked transaction counts as not owning it.
    func hasAppleEntitlement() async -> Bool {
        for await result in Transaction.currentEntitlements {
            guard case .verified(let t) = result else { continue }
            if t.productID == Self.productID && t.revocationDate == nil {
                return true
            }
        }
        return false
    }

    // MARK: - Apple claim (Phase 4)

    /// Claim one verified transaction on our server (POST
    /// /accounts/apple-claim) so the $7.99 also unlocks the website —
    /// buy on either side, unlocked on both after sign-in. Needs a
    /// parent sign-in; when signed out the claim is skipped and retried
    /// at the next entitlement check while signed in. The server
    /// verifies the JWS itself and is idempotent on the original
    /// transaction id, so re-claiming is harmless.
    func claim(jws: String) async {
        guard AuthService.shared.isSignedIn else { return }
        guard let body = try? JSONSerialization.data(
            withJSONObject: ["signedTransactionInfo": jws]) else { return }
        do {
            _ = try await AuthService.shared.authorizedData(
                path: "/accounts/apple-claim", method: "POST", jsonBody: body)
        } catch {
            // 409 = this purchase already belongs to another family:
            // say so plainly. Anything else is transient (offline, a
            // hiccup) and retries at the next entitlement check.
            if let authError = error as? AuthError,
               case .server(let detail) = authError,
               detail.contains("another family") {
                errorMessage = detail
            }
        }
    }

    /// Claim the current entitlement (if any) on the server. Called
    /// after sign-in and on launch, so a purchase made while signed out
    /// still links once the parent signs in.
    func claimAppleUnlock() async {
        guard AuthService.shared.isSignedIn else { return }
        for await result in Transaction.currentEntitlements {
            guard case .verified(let t) = result,
                  t.productID == Self.productID,
                  t.revocationDate == nil else { continue }
            await claim(jws: result.jwsRepresentation)
            return
        }
    }

    func purchase() async {
        errorMessage = nil
        guard let product else {
            errorMessage = "Couldn't reach the App Store. Check your connection and try again."
            return
        }
        isPurchasing = true
        defer { isPurchasing = false }
        do {
            // appAccountToken (Phase 4): one stable UUID per device, kept
            // in the Keychain, so Apple — and our server, which records
            // it on claim — can tie this purchase to the signed-in family.
            let result = try await product.purchase(options: [.appAccountToken(KeychainStore.appAccountToken())])
            switch result {
            case .success(let verification):
                switch verification {
                case .verified(let transaction):
                    isUnlocked = true
                    await transaction.finish()
                    let jws = verification.jwsRepresentation
                    Task { await self.claim(jws: jws) }
                case .unverified:
                    errorMessage = "Purchase couldn't be verified. Try Restore Purchases."
                }
            case .userCancelled:
                break // Tapped away — no error, no nag.
            case .pending:
                errorMessage = "Waiting on a parent's approval (Ask to Buy)."
            @unknown default:
                break
            }
        } catch {
            errorMessage = "Purchase failed. Please try again."
        }
    }

    func restore() async {
        errorMessage = nil
        isPurchasing = true
        defer { isPurchasing = false }
        do {
            try await AppStore.sync()
            await checkEntitlements()
            if !isUnlocked {
                errorMessage = "No purchase found on this Apple ID."
            }
        } catch {
            errorMessage = "Restore failed. Check your connection."
        }
    }
}

/// The $7.99 one-time unlock sheet. Opens from any locked content, and once
/// (celebratory) when the kid finishes everything free.
struct PaywallView: View {
    private enum GateAction { case purchase, restore, gift }

    @ObservedObject var premium = PremiumManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showingGiftSheet = false
    @State private var pendingGateAction: GateAction?
    @State private var approvedGateAction: GateAction?

    private var priceHeadline: String {
        if let price = premium.product?.displayPrice {
            return "One payment of \(price). Yours forever. No subscription."
        }
        return "One-time payment. Yours forever. No subscription."
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Text("\u{1F513}")
                        .font(.system(size: 64))
                    Text("Unlock Everything!")
                        .font(.largeTitle).bold()
                    Text(priceHeadline)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    VStack(alignment: .leading, spacing: 12) {
                        unlockRow("\u{270D}\u{FE0F}", "Writing practice", "Trace & write every letter + your name")
                        unlockRow("\u{1F3AE}", "Unlimited quizzes", "As many questions as you want")
                        unlockRow("\u{1F6A9}", "All missions", "Real-world missions with the family")
                        unlockRow("\u{1F3A8}", "Every decoration", "Fill your Ghar — festivals, animals & more")
                        unlockRow("\u{1F3D4}\u{FE0F}", "Festivals & conversations", "Tihar, colors, chats & beyond")
                    }
                    .padding()
                    .background(Color(.systemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    if let product = premium.product {
                        Button {
                            pendingGateAction = .purchase
                        } label: {
                            if premium.isPurchasing {
                                ProgressView().tint(.white)
                            } else {
                                Text("Unlock for \(product.displayPrice)").bold()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(premium.isPurchasing)
                    } else {
                        VStack(spacing: 8) {
                            Text("Connect to the internet to unlock.")
                                .foregroundStyle(.secondary)
                            Button("Try again") {
                                Task { await premium.loadProduct() }
                            }
                            .font(.subheadline)
                        }
                    }

                    if let err = premium.errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    }

                    Button("Restore Purchases") {
                        pendingGateAction = .restore
                    }
                    .font(.subheadline)
                    .disabled(premium.isPurchasing)

                    // Gift Ghar: gated behind ParentalGateView (Kids Category
                    // Guideline 1.3 — external App Store URL & system share sheet).
                    Button {
                        pendingGateAction = .gift
                    } label: {
                        Label("Gift Ghar", systemImage: "gift.fill")
                    }
                    .font(.subheadline)
                    .disabled(premium.isPurchasing)
                    .sheet(isPresented: $showingGiftSheet) {
                        GiftGharSheet(displayPrice: premium.product?.displayPrice)
                    }

                    Text("Payment is handled securely by Apple. No account needed.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .padding()
            }
            .navigationTitle("Ghar Premium")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .onAppear {
                premium.errorMessage = nil
            }
            .task {
                if premium.product == nil {
                    await premium.loadProduct()
                }
            }
            .sheet(isPresented: Binding(
                get: { pendingGateAction != nil },
                set: { if !$0 { pendingGateAction = nil } }
            ), onDismiss: {
                guard let action = approvedGateAction else { return }
                approvedGateAction = nil
                switch action {
                case .purchase:
                    Task { await premium.purchase() }
                case .restore:
                    Task { await premium.restore() }
                case .gift:
                    showingGiftSheet = true
                }
            }) {
                let action = pendingGateAction
                ParentalGateView {
                    approvedGateAction = action
                }
            }
            .onChange(of: premium.isUnlocked) { _, unlocked in
                if unlocked { dismiss() }
            }
        }
    }

    private func unlockRow(_ emoji: String, _ title: String, _ sub: String) -> some View {
        HStack(spacing: 12) {
            Text(emoji).font(.title2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(sub).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}

/// Parental gate (App Store Guideline 1.3): an adult-level task that must be
/// completed before the StoreKit purchase can start. A small child tapping
/// around can't pass it.
struct ParentalGateView: View {
    var message: String = "Only a grown-up can unlock Ghar Premium. Press and hold the button below until it fills up."
    var footer: String = "A purchase never starts without a grown-up's hold."
    /// Called once the grown-up completes the hold.
    var onPassed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var progress = 0.0
    @State private var timer: Timer?
    @State private var completed = false

    private let holdSeconds = 2.5

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            Text("🧑‍🧒").font(.system(size: 72))
            Text("Grown-ups only")
                .font(.largeTitle).bold()
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 18)
                    .fill(Color(.systemGroupedBackground))
                GeometryReader { geo in
                    RoundedRectangle(cornerRadius: 18)
                        .fill(Color.accentColor)
                        .frame(width: geo.size.width * max(0, min(1, progress)))
                }
                Text(progress >= 1 ? "✓" : "Hold to continue")
                    .bold()
                    .frame(maxWidth: .infinity)
            }
            .frame(height: 68)
            .padding(.horizontal, 32)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in startHold() }
                    .onEnded { _ in cancelHold() }
            )
            .accessibilityLabel("Press and hold to confirm you are a grown-up")
            Spacer()
            Text(footer)
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding()
        .onDisappear { timer?.invalidate() }
    }

    private func startHold() {
        guard timer == nil, !completed, progress < 1 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { t in
            guard !completed else { t.invalidate(); return }
            progress += 0.05 / holdSeconds
            if progress >= 1 {
                completed = true
                t.invalidate()
                timer = nil
                dismiss()
                onPassed()
            }
        }
    }

    private func cancelHold() {
        timer?.invalidate()
        timer = nil
        if progress < 1 { progress = 0 }
    }
}

/// Gift Ghar: the sheet behind the paywall's "Gift Ghar" button.
/// Pre-written message for a parent/grandparent + system share sheet.
/// The grown-up buys the $7.99 unlock (or it's already shared with them
/// via Family Sharing) — no account, no codes, nothing to redeem.
struct GiftGharSheet: View {
    var displayPrice: String? = nil
    @Environment(\.dismiss) private var dismiss

    /// The App Store link, once Ghar is published.
    /// The live App Store link (set at submission, 2026-10-23).
    static let appStoreURL = "https://apps.apple.com/app/id6819509554"

    private var giftMessage: String {
        let pricePart = displayPrice.map { "it's \($0) one time" } ?? "it's a one-time unlock"
        var msg = "Please gift me Ghar Premium! I want to learn Nepali \u{2014} \(pricePart) (no subscription) and unlocks writing practice, quizzes, missions, festivals, and my whole Ghar house. \u{2764}\u{FE0F}"
        if !Self.appStoreURL.isEmpty {
            msg += "\n\n" + Self.appStoreURL
        }
        return msg
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text("\u{1F381}").font(.system(size: 64))
                Text("Gift Ghar")
                    .font(.title2).bold()
                Text("Send this to a parent or grandparent \u{2014} they'll know what to do!")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text(giftMessage)
                    .font(.body)
                    .padding()
                    .background(Color(.systemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                ShareLink(item: giftMessage) {
                    Label("Send gift message", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Spacer()
            }
            .padding()
            .navigationTitle("Gift Ghar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}

