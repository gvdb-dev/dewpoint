import Foundation
import Testing
@testable import ArchiveCore

/// Entitlements that change when told to, as a store's would.
@MainActor
private final class FakeEntitlements: Entitlements {
    var isPro = false
    var price: String?
    var canPurchase: Bool { true }
    var outcome: Result<PurchaseOutcome, Error> = .success(.bought)
    var restoreError: Error?
    var restoreUnlocks = false
    private var observers: [@MainActor () -> Void] = []

    func observeChanges(_ action: @escaping @MainActor () -> Void) { observers.append(action) }

    func set(pro: Bool? = nil, price: String? = nil) {
        if let pro { isPro = pro }
        if let price { self.price = price }
        for observer in observers { observer() }
    }

    func buy() async throws -> PurchaseOutcome {
        let outcome = try outcome.get()
        if outcome == .bought { set(pro: true) }
        return outcome
    }

    func restore() async throws {
        if let restoreError { throw restoreError }
        if restoreUnlocks { set(pro: true) }
    }
}

private struct Offline: LocalizedError {
    var errorDescription: String? { "You're offline." }
}

@MainActor @Suite struct ProStateTests {
    @Test func flipIsReportedOnceEachWay() {
        let store = FakeEntitlements()
        let pro = ProState(store)
        var flips: [Bool] = []
        pro.onFlip = { flips.append($0) }
        store.set(price: "4,99 €")
        #expect(flips.isEmpty)
        #expect(pro.pitch == "That's in DewPoint Pro, one payment of 4,99 €.")
        store.set(pro: true)
        store.set(pro: true)
        #expect(flips == [true])
        #expect(pro.isPro)
        // A refund or revocation locks again.
        store.set(pro: false)
        #expect(flips == [true, false])
        #expect(!pro.isPro)
    }

    @Test func startsAsTheEntitlementsAre() {
        let store = FakeEntitlements()
        store.isPro = true
        store.price = "$4.99"
        let pro = ProState(store)
        #expect(pro.isPro)
        #expect(pro.price == "$4.99")
        #expect(pro.canPurchase)
        #expect(!ProState(FreeEntitlements()).canPurchase)
    }

    @Test func boughtUnlocksWithNothingToSay() async {
        let store = FakeEntitlements()
        let pro = ProState(store)
        #expect(await pro.buy() == nil)
        #expect(pro.isPro)
        #expect(!pro.waitingForApproval)
    }

    @Test func askToBuyWaitsUntilApproved() async {
        let store = FakeEntitlements()
        store.outcome = .success(.pending)
        let pro = ProState(store)
        var flips: [Bool] = []
        pro.onFlip = { flips.append($0) }
        #expect(await pro.buy() == nil)
        #expect(pro.waitingForApproval)
        #expect(pro.buyHeldBack)
        #expect(!pro.isPro)
        #expect(ProLimits.waitingForApproval == "Waiting for approval. Pro unlocks when it's approved.")
        // Approved later, through the store's updates.
        store.set(pro: true)
        #expect(!pro.waitingForApproval)
        #expect(!pro.buyHeldBack)
        #expect(flips == [true])
    }

    @Test func declinedAskToBuyLetsBuyAgainLater() async throws {
        let store = FakeEntitlements()
        store.outcome = .success(.pending)
        let pro = ProState(store, approvalWait: .milliseconds(50))
        #expect(await pro.buy() == nil)
        #expect(pro.buyHeldBack)
        #expect(pro.waitingForApproval)
        // Declined: nothing comes back, so after the wait Buy works again; the text stays.
        try await Task.sleep(for: .milliseconds(300))
        #expect(!pro.buyHeldBack)
        #expect(pro.waitingForApproval)
    }

    @Test func reopeningSettingsLetsBuyAgainAtOnce() async {
        let store = FakeEntitlements()
        store.outcome = .success(.pending)
        let pro = ProState(store)
        #expect(await pro.buy() == nil)
        #expect(pro.buyHeldBack)
        pro.allowBuyingAgain()
        #expect(!pro.buyHeldBack)
        #expect(pro.waitingForApproval)
        // Approved after all.
        store.set(pro: true)
        #expect(!pro.waitingForApproval)
        #expect(!pro.buyHeldBack)
    }

    @Test func failuresAreToldApart() async {
        let store = FakeEntitlements()
        let pro = ProState(store)
        store.outcome = .failure(Offline())
        #expect(await pro.buy() == "The purchase didn't go through. Nothing was charged.")
        store.outcome = .success(.unverified)
        #expect(await pro.buy() == ProLimits.purchaseUnverified)
        #expect(!ProLimits.purchaseUnverified.contains("Nothing was charged"))
        store.outcome = .success(.cancelled)
        #expect(await pro.buy() == nil)
        #expect(!pro.isPro)
    }

    @Test func restoreSaysWhatHappened() async {
        let store = FakeEntitlements()
        let pro = ProState(store)
        store.restoreError = Offline()
        #expect(await pro.restore() == "Couldn't check with the App Store: You're offline.")
        store.restoreError = nil
        #expect(await pro.restore() == "No purchase of DewPoint Pro was found for this Apple Account.")
        store.restoreUnlocks = true
        #expect(await pro.restore() == nil)
        #expect(pro.isPro)
    }
}
