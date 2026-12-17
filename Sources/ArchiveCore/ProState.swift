import Foundation
import Observation

/// What the app shows about Pro, kept in step with the entitlements: whether it is
/// unlocked, its price, and whether a purchase waits for approval. `onFlip` is told each
/// time Pro is unlocked or locked (bought, approved, restored, refunded or revoked), so the
/// app can rebuild what it copies without a relaunch.
@MainActor
@Observable
public final class ProState {
    public private(set) var isPro: Bool
    public private(set) var price: String?
    /// Ask to Buy: bought, but not approved yet. Cleared when Pro is unlocked or locked.
    public private(set) var waitingForApproval = false
    /// Buy is held back while an Ask to Buy waits, but only for `approvalWait` or until
    /// Settings opens again: a declined request sends nothing back.
    public private(set) var buyHeldBack = false
    @ObservationIgnored private let approvalWait: Duration
    @ObservationIgnored private var holdBack: Task<Void, Never>?
    @ObservationIgnored public var onFlip: (@MainActor (Bool) -> Void)?
    @ObservationIgnored private let entitlements: any Entitlements

    public init(_ entitlements: any Entitlements, approvalWait: Duration = .seconds(600)) {
        self.entitlements = entitlements
        self.approvalWait = approvalWait
        isPro = entitlements.isPro
        price = entitlements.price
        entitlements.observeChanges { [weak self] in self?.update() }
    }

    /// Whether this build sells Pro (the open app doesn't).
    public var canPurchase: Bool { entitlements.canPurchase }
    /// "That's in Pro", with the store's price when known.
    public var pitch: String { ProLimits.pitch(price: price) }

    private func update() {
        price = entitlements.price
        let now = entitlements.isPro
        guard now != isPro else { return }
        isPro = now
        waitingForApproval = false
        allowBuyingAgain()
        onFlip?(now)
    }

    /// Lets Buy be clicked again while an Ask to Buy still waits (it may have been declined).
    public func allowBuyingAgain() {
        holdBack?.cancel()
        holdBack = nil
        buyHeldBack = false
    }

    /// Buys Pro; the text to show if it didn't simply work or was cancelled.
    public func buy() async -> String? {
        do {
            switch try await entitlements.buy() {
            case .bought, .cancelled:
                return nil
            case .pending:
                waitingForApproval = true
                buyHeldBack = true
                holdBack?.cancel()
                let wait = approvalWait
                holdBack = Task { [weak self] in
                    try? await Task.sleep(for: wait)
                    guard !Task.isCancelled else { return }
                    self?.buyHeldBack = false
                }
                return nil
            case .unverified:
                return ProLimits.purchaseUnverified
            }
        } catch {
            return ProLimits.purchaseFailed
        }
    }

    /// Restores Pro; the text to show if it isn't unlocked after.
    public func restore() async -> String? {
        do {
            try await entitlements.restore()
        } catch {
            return ProLimits.restoreFailed(error.localizedDescription)
        }
        return isPro ? nil : ProLimits.nothingToRestore
    }
}
