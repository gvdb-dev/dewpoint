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
    /// Buys Pro. Returns once it is bought, waiting for approval, or cancelled.
    func buy() async throws
    /// Asks the store again for anything bought on this account.
    func restore() async
    /// Calls `action` each time `isPro` or `price` changes (a purchase, a refund).
    func observeChanges(_ action: @escaping @MainActor () -> Void)
}

extension Entitlements {
    public var canPurchase: Bool { false }
    public var price: String? { nil }
    public func buy() async throws {}
    public func restore() async {}
    public func observeChanges(_ action: @escaping @MainActor () -> Void) {}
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

    /// The other folders copied: without Pro, none.
    public static func usableFolders<T>(_ all: [T], isPro: Bool) -> [T] {
        isPro ? all : []
    }
}
