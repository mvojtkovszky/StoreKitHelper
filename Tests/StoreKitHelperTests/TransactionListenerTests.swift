import Foundation
import Testing
@testable import StoreKitHelper

@MainActor
@Suite struct TransactionListenerTests {

    private let past = Date(timeIntervalSinceNow: -3600)
    private let future = Date(timeIntervalSinceNow: 3600)

    /// A synced helper owning `owned`, with a counter of external-change callbacks.
    private func syncedHelper(
        _ store: FakeStoreClient,
        owned: [TestProduct] = [],
        autoFinishTransactions: Bool = true,
        grantExternalEntitlements: Bool = true
    ) async -> (PurchaseHelper, Counter) {
        store.entitlements = owned.map { ($0.rawValue, nil) }
        let helper = PurchaseHelper(
            productIds: TestProduct.allCases.map { $0.getId() },
            autoFinishTransactions: autoFinishTransactions,
            grantExternalEntitlements: grantExternalEntitlements,
            storeClient: store
        )
        await helper.syncPurchasesAndWait()
        let counter = Counter()
        helper.onPurchasesChangedExternally = { counter.value += 1 }
        return (helper, counter)
    }

    /// Sets what the store's current entitlements say from now on.
    private func storeOwns(_ store: FakeStoreClient, _ products: [TestProduct]) {
        store.entitlements = products.map { ($0.rawValue, nil) }
    }

    /// Delivers an update and waits until the listener has handled it.
    private func deliver(_ transaction: StoreTransaction, to helper: PurchaseHelper, via store: FakeStoreClient) async {
        let handled = helper.handledTransactionUpdatesForTesting
        store.updatesContinuation.yield(transaction)
        await settle(until: { helper.handledTransactionUpdatesForTesting > handled })
        #expect(helper.handledTransactionUpdatesForTesting == handled + 1)
    }

    private func entitlementChecks(_ store: FakeStoreClient) -> Int {
        store.calls.filter { $0 == "entitlements" }.count
    }

    // MARK: Granting

    @Test func validTransactionIsGrantedAndReported() async {
        let store = FakeStoreClient()
        let (helper, counter) = await syncedHelper(store)

        await deliver(store.transaction(TestProduct.yearly.rawValue, expiration: future), to: helper, via: store)

        #expect(helper.isPurchased(TestProduct.yearly))
        #expect(counter.value == 1)
        #expect(store.finished == [TestProduct.yearly.rawValue])
        #expect(entitlementChecks(store) == 1) // only the initial sync
    }

    @Test func transactionForAnOwnedProductChangesNothing() async {
        let store = FakeStoreClient()
        let (helper, counter) = await syncedHelper(store, owned: [.yearly])

        await deliver(store.transaction(TestProduct.yearly.rawValue, expiration: future), to: helper, via: store)

        #expect(helper.purchasedProductIdsForTesting == [TestProduct.yearly.rawValue])
        #expect(counter.value == 0)
    }

    @Test func updatesAreNotFinishedWithoutAutoFinish() async {
        let store = FakeStoreClient()
        let (helper, _) = await syncedHelper(store, autoFinishTransactions: false)

        await deliver(store.transaction(TestProduct.yearly.rawValue), to: helper, via: store)

        #expect(helper.isPurchased(TestProduct.yearly))
        #expect(store.finished.isEmpty)
    }

    // MARK: An update that no longer grants access

    @Test(arguments: ["revoked", "expired", "upgraded"])
    func productTheStoreNoLongerListsIsRemoved(kind: String) async {
        let store = FakeStoreClient()
        let (helper, counter) = await syncedHelper(store, owned: [.yearly, .lifetime])
        storeOwns(store, [.lifetime])
        let transaction = switch kind {
        case "revoked": store.transaction(TestProduct.yearly.rawValue, revoked: true)
        case "expired": store.transaction(TestProduct.yearly.rawValue, expiration: past)
        default: store.transaction(TestProduct.yearly.rawValue, expiration: future, upgraded: true)
        }

        await deliver(transaction, to: helper, via: store)

        #expect(!helper.isPurchased(TestProduct.yearly))
        #expect(helper.isPurchased(TestProduct.lifetime))
        #expect(counter.value == 1)
        #expect(entitlementChecks(store) == 2)
        #expect(store.finished.contains(TestProduct.yearly.rawValue))
    }

    @Test func expiredUpdateInTheGracePeriodKeepsTheProduct() async {
        let store = FakeStoreClient()
        let (helper, counter) = await syncedHelper(store, owned: [.yearly])
        // the store still entitles the subscription although its last transaction has expired

        await deliver(store.transaction(TestProduct.yearly.rawValue, expiration: past), to: helper, via: store)

        #expect(helper.isPurchased(TestProduct.yearly))
        #expect(counter.value == 0)
        #expect(entitlementChecks(store) == 2)
    }

    @Test func oldExpiredRenewalAfterANewerOneKeepsTheProduct() async {
        let store = FakeStoreClient()
        let (helper, counter) = await syncedHelper(store)
        storeOwns(store, [.monthly])

        await deliver(store.transaction(TestProduct.monthly.rawValue, expiration: future), to: helper, via: store)
        await deliver(store.transaction(TestProduct.monthly.rawValue, expiration: past), to: helper, via: store)

        #expect(helper.isPurchased(TestProduct.monthly))
        #expect(counter.value == 1) // the grant only
    }

    @Test func upgradesOldSideAfterTheNewOneRemovesOnlyTheOldProduct() async {
        let store = FakeStoreClient()
        let (helper, counter) = await syncedHelper(store, owned: [.monthly])
        storeOwns(store, [.yearly])

        await deliver(store.transaction(TestProduct.yearly.rawValue, expiration: future), to: helper, via: store)
        await deliver(store.transaction(TestProduct.monthly.rawValue, expiration: future, upgraded: true), to: helper, via: store)

        #expect(helper.purchasedProductIdsForTesting == [TestProduct.yearly.rawValue])
        #expect(counter.value == 2)
    }

    @Test func updateForAProductThatIsNotListedNeitherGrantsNorAsksTheStore() async {
        let store = FakeStoreClient()
        let (helper, counter) = await syncedHelper(store)
        storeOwns(store, [.monthly, .yearly]) // would be wrong to add from here

        await deliver(store.transaction(TestProduct.monthly.rawValue, revoked: true), to: helper, via: store)
        await deliver(store.transaction(TestProduct.yearly.rawValue, expiration: past), to: helper, via: store)

        #expect(!helper.isPurchasedAnyOf(TestProduct.all))
        #expect(counter.value == 0)
        #expect(entitlementChecks(store) == 1)
    }

    @Test func checkNeitherHoldsTheLineNorMarksPurchasesSynced() async {
        let store = FakeStoreClient()
        let helper = PurchaseHelper(
            productIds: TestProduct.allCases.map { $0.getId() },
            autoFinishTransactions: true, grantExternalEntitlements: true, storeClient: store
        )
        // granted by the listener before any sync
        await deliver(store.transaction(TestProduct.yearly.rawValue), to: helper, via: store)
        let gate = Gate()
        store.nextEntitlementsGate = gate

        store.updatesContinuation.yield(store.transaction(TestProduct.yearly.rawValue, revoked: true))
        await settle(until: { store.calls == ["entitlements"] })
        #expect(store.calls == ["entitlements"])
        #expect(!helper.loadingInProgress)
        // a fire-and-forget call is not blocked by the check
        helper.syncPurchases()
        #expect(helper.loadingInProgress)
        await settle(until: { !helper.loadingInProgress })
        gate.open()
        await settle(until: { helper.handledTransactionUpdatesForTesting == 2 })

        #expect(helper.handledTransactionUpdatesForTesting == 2)
        #expect(!helper.loadingInProgress)
    }

    @Test func checkAloneDoesNotMarkPurchasesSynced() async {
        let store = FakeStoreClient()
        let helper = PurchaseHelper(
            productIds: TestProduct.allCases.map { $0.getId() },
            autoFinishTransactions: true, grantExternalEntitlements: true, storeClient: store
        )
        await deliver(store.transaction(TestProduct.yearly.rawValue), to: helper, via: store)
        await deliver(store.transaction(TestProduct.yearly.rawValue, revoked: true), to: helper, via: store)

        #expect(store.calls == ["entitlements"])
        #expect(!helper.purchasesSynced)
        #expect(helper.purchasedProductIdsForTesting.isEmpty)
    }

    // MARK: Interleavings with the helper's own operations

    @Test func purchaseCompletingDuringTheCheckIsNotUndone() async {
        let store = FakeStoreClient()
        store.productsResult = .success(TestProduct.allCases.map { FakeProduct(id: $0.getId()) })
        let (helper, counter) = await syncedHelper(store, owned: [.yearly])
        await helper.fetchProductsAndWait()
        // refunded: the store no longer lists it when the listener asks...
        storeOwns(store, [])
        let gate = Gate()
        store.nextEntitlementsGate = gate
        store.updatesContinuation.yield(store.transaction(TestProduct.yearly.rawValue, revoked: true))
        await settle(until: { entitlementChecks(store) == 2 })
        #expect(entitlementChecks(store) == 2)

        // ...and the user buys it again while that answer is on its way
        store.purchaseResult = .success(.verified(store.transaction(TestProduct.yearly.rawValue, expiration: future)))
        let result = await helper.purchaseAndWait(TestProduct.yearly)
        #expect(label(result) == "purchased")
        gate.open()
        await settle(until: { helper.handledTransactionUpdatesForTesting == 1 })

        #expect(helper.handledTransactionUpdatesForTesting == 1)
        #expect(helper.isPurchased(TestProduct.yearly))
        #expect(counter.value == 0)
    }

    @Test func syncLandingDuringTheCheckWins() async {
        let store = FakeStoreClient()
        let (helper, counter) = await syncedHelper(store, owned: [.yearly])
        // the listener's check sees no entitlement (a stale moment)...
        storeOwns(store, [])
        let gate = Gate()
        store.nextEntitlementsGate = gate
        store.updatesContinuation.yield(store.transaction(TestProduct.yearly.rawValue, expiration: past))
        await settle(until: { entitlementChecks(store) == 2 })

        // ...while a sync that runs meanwhile finds it renewed
        storeOwns(store, [.yearly])
        await helper.syncPurchasesAndWait()
        gate.open()
        await settle(until: { helper.handledTransactionUpdatesForTesting == 1 })

        #expect(helper.handledTransactionUpdatesForTesting == 1)
        #expect(helper.isPurchased(TestProduct.yearly))
        #expect(counter.value == 0)
    }

    @Test func fetchDuringTheCheckDoesNotStopAConfirmedRemoval() async {
        let store = FakeStoreClient()
        store.productsResult = .success([])
        let (helper, counter) = await syncedHelper(store, owned: [.yearly])
        storeOwns(store, [])
        let gate = Gate()
        store.nextEntitlementsGate = gate
        store.updatesContinuation.yield(store.transaction(TestProduct.yearly.rawValue, revoked: true))
        await settle(until: { entitlementChecks(store) == 2 })

        await helper.fetchProductsAndWait()
        gate.open()
        await settle(until: { helper.handledTransactionUpdatesForTesting == 1 })

        #expect(!helper.isPurchased(TestProduct.yearly))
        #expect(counter.value == 1)
    }

    // MARK: grantExternalEntitlements: false

    @Test func withoutGrantExternalEntitlementsNothingIsGrantedButAConfirmedLossRemoves() async {
        let store = FakeStoreClient()
        let (helper, counter) = await syncedHelper(store, owned: [.lifetime, .yearly], grantExternalEntitlements: false)

        await deliver(store.transaction(TestProduct.monthly.rawValue), to: helper, via: store)
        #expect(!helper.isPurchased(TestProduct.monthly))
        #expect(counter.value == 0)

        // grace period: still listed, kept
        await deliver(store.transaction(TestProduct.yearly.rawValue, expiration: past), to: helper, via: store)
        #expect(helper.isPurchased(TestProduct.yearly))
        #expect(counter.value == 0)

        // confirmed loss: removed
        storeOwns(store, [.yearly])
        await deliver(store.transaction(TestProduct.lifetime.rawValue, revoked: true), to: helper, via: store)
        #expect(!helper.isPurchased(TestProduct.lifetime))
        #expect(helper.isPurchased(TestProduct.yearly))
        #expect(counter.value == 1)
    }

    // MARK: Lifetime and rules

    @Test func listenerStopsWhenTheHelperGoesAway() async {
        let store = FakeStoreClient()
        var helper: PurchaseHelper? = PurchaseHelper(
            productIds: [], autoFinishTransactions: true, grantExternalEntitlements: true, storeClient: store
        )
        await settle(maxYields: 20) // let the listener start iterating
        #expect(helper != nil)
        #expect(!store.updatesTerminated.withLock { $0 })

        helper = nil
        await settle(until: { store.updatesTerminated.withLock { $0 } })

        #expect(store.updatesTerminated.withLock { $0 })
    }

    @Test func grantsAccessRules() {
        let now = Date()
        #expect(StoreTransaction(productId: "a").grantsAccess(now: now))
        #expect(StoreTransaction(productId: "a", expirationDate: now.addingTimeInterval(1)).grantsAccess(now: now))
        #expect(!StoreTransaction(productId: "a", expirationDate: now).grantsAccess(now: now))
        #expect(!StoreTransaction(productId: "a", revocationDate: now.addingTimeInterval(-1)).grantsAccess(now: now))
        #expect(!StoreTransaction(productId: "a", isUpgraded: true).grantsAccess(now: now))
    }
}

@MainActor
final class Counter {
    var value = 0
}
