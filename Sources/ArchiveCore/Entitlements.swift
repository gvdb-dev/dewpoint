import Foundation

/// Whether Pro is unlocked, and how to buy it. The open app has no purchase code and is
/// never Pro: it keeps every default below, so nothing offers to buy. The App Store build
/// supplies its own.
@MainActor
public protocol Entitlements: Sendable {
    var isPro: Bool { get }
    /// Whether this build can sell Pro (shows Buy and Restore Purchases).
    var canPurchase: Bool { get }
    /// Pro's price in the buyer's own currency, once the store has said.
    var price: String? { get }
    /// Buys Pro. Throws only when nothing was bought (and so nothing charged).
    func buy() async throws -> PurchaseOutcome
    /// Asks the store again for anything bought on this account. Throws if the store
    /// couldn't be asked (offline, or the sign-in was cancelled).
    func restore() async throws
    /// Calls `action` each time `isPro` or `price` changes (a purchase, a refund).
    func observeChanges(_ action: @escaping @MainActor () -> Void)
}

extension Entitlements {
    public var canPurchase: Bool { false }
    public var price: String? { nil }
    public func buy() async throws -> PurchaseOutcome { .cancelled }
    public func restore() async throws {}
    public func observeChanges(_ action: @escaping @MainActor () -> Void) {}
}

/// How a purchase ended, short of an error.
public enum PurchaseOutcome: Sendable, Equatable {
    case bought
    /// Ask to Buy: waiting for someone in the family to approve. Pro unlocks when they do.
    case pending
    case cancelled
    /// The store said it went through but its receipt couldn't be verified.
    case unverified
}

/// The open app: never Pro, never changes.
public struct FreeEntitlements: Entitlements {
    public init() {}
    public var isPro: Bool { false }
}

/// What the free app does: Photos and iCloud Drive to one destination. Pro adds more
/// destinations and other folders on the Mac.
public enum ProLimits {
    /// The price shown until the store has given its own, in the buyer's currency.
    public static let fallbackPrice = "US$4.99"
    public static let pitch = pitch(price: nil)
    /// Beside a destination beyond the free one, when Pro isn't unlocked.
    public static let lockedDestination = "Copying here needs DewPoint Pro. Files already here are still checked."
    public static let waitingForApproval = "Waiting for approval. Pro unlocks when it's approved."
    public static let purchaseFailed = "The purchase didn't go through. Nothing was charged."
    public static let purchaseUnverified = "The App Store couldn't confirm the purchase. If you were charged, Restore Purchases unlocks Pro once it is confirmed."
    public static let nothingToRestore = "No purchase of DewPoint Pro was found for this Apple Account."

    public static func restoreFailed(_ reason: String) -> String {
        "Couldn't check with the App Store: \(reason)"
    }

    /// "That's in Pro", with the store's price when it is known.
    public static func pitch(price: String?) -> String {
        "That's in DewPoint Pro, one payment of \(price ?? fallbackPrice)."
    }

    public static func canAddDestination(have count: Int, isPro: Bool) -> Bool {
        isPro || count < 1
    }

    public static func canAddFolder(isPro: Bool) -> Bool {
        isPro
    }

    /// The destinations copied to: without Pro (say after a refund), only the first.
    public static func usableDestinations<T>(_ all: [T], isPro: Bool) -> [T] {
        isPro ? all : Array(all.prefix(1))
    }

    /// The destinations not copied to without Pro: still checked (looked for, audited, their
    /// lists kept current), so losing Pro never stops checking what is already there.
    public static func lockedDestinations<T>(_ all: [T], isPro: Bool) -> [T] {
        isPro ? [] : Array(all.dropFirst())
    }

    /// The other folders copied: without Pro, none.
    public static func usableFolders<T>(_ all: [T], isPro: Bool) -> [T] {
        isPro ? all : []
    }
}
