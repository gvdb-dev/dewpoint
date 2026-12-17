import Foundation

/// Whether Pro is unlocked. The open app has no purchase code and is never Pro; the App
/// Store build supplies its own.
public protocol Entitlements: Sendable {
    var isPro: Bool { get }
}

public struct FreeEntitlements: Entitlements {
    public init() {}
    public var isPro: Bool { false }
}

/// What the free app does: Photos and iCloud Drive to one destination. Pro adds more
/// destinations and other folders on the Mac.
public enum ProLimits {
    public static let pitch = "That's in DewPoint Pro, one payment of US$4.99."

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
