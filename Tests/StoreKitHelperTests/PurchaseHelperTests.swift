import Foundation
import StoreKit
import Testing
@testable import StoreKitHelper

enum TestProduct: String, CaseIterable, ProductRepresentable {
    case monthly = "app.monthly"
    case yearly = "app.yearly"
    case lifetime = "app.lifetime"

    func getId() -> String { rawValue }

    /// `isPurchasedAnyOf` takes a collection of `any ProductRepresentable`, as in Fluid Patrol's `ProProduct.all`
    static var all: [any ProductRepresentable] { allCases.map { $0 } }
}

@MainActor
private func makeHelper(
    _ store: FakeStoreClient,
    autoFinishTransactions: Bool = true,
    grantExternalEntitlements: Bool = true
) -> PurchaseHelper {
    PurchaseHelper(
        productIds: TestProduct.allCases.map { $0.getId() },
        autoFinishTransactions: autoFinishTransactions,
        grantExternalEntitlements: grantExternalEntitlements,
        storeClient: store
    )
}

private let allFakeProducts = TestProduct.allCases.map { FakeProduct(id: $0.getId()) }

func label(_ result: PurchaseResult) -> String {
    switch result {
    case .purchased: return "purchased"
    case .cancelled: return "cancelled"
    case .pending: return "pending"
    case .failed(.productNotFound): return "failed productNotFound"
    case .failed(.unverified): return "failed unverified"
    case .failed(.error): return "failed error"
    case .failed(.unknownResult): return "failed unknownResult"
    }
}

private func label(_ result: RestoreResult) -> String {
    switch result {
    case .completed(let anyPurchased): return "completed \(anyPurchased)"
    case .cancelled: return "cancelled"
    case .failed: return "failed"
    }
}

// MARK: - Purchase

@MainActor
@Suite struct PurchaseTests {

    /// A helper with products fetched and purchases synced (nothing owned).
    private func readyHelper(_ store: FakeStoreClient, autoFinishTransactions: Bool = true) async -> PurchaseHelper {
        store.productsResult = .success(allFakeProducts)
        let helper = makeHelper(store, autoFinishTransactions: autoFinishTransactions)
        await helper.fetchAndSyncAndWait()
        return helper
    }

    @Test func verifiedPurchaseIsGrantedAndFinished() async {
        let store = FakeStoreClient()
        let helper = await readyHelper(store)
        store.purchaseResult = .success(.verified(store.transaction(TestProduct.yearly.rawValue)))

        let result = await helper.purchaseAndWait(TestProduct.yearly)

        #expect(label(result) == "purchased")
        #expect(helper.isPurchased(TestProduct.yearly))
        #expect(!helper.isPurchased(TestProduct.monthly))
        #expect(store.finished == [TestProduct.yearly.rawValue])
        #expect(!helper.loadingInProgress)
    }

    @Test func verifiedPurchaseIsNotFinishedWithoutAutoFinish() async {
        let store = FakeStoreClient()
        let helper = await readyHelper(store, autoFinishTransactions: false)
        store.purchaseResult = .success(.verified(store.transaction(TestProduct.yearly.rawValue)))

        let result = await helper.purchaseAndWait(TestProduct.yearly)

        #expect(label(result) == "purchased")
        #expect(helper.isPurchased(TestProduct.yearly))
        #expect(store.finished.isEmpty)
    }

    @Test(arguments: [
        ("unverified", "failed unverified"),
        ("cancelled", "cancelled"),
        ("pending", "pending"),
        ("unknown", "failed unknownResult"),
        ("thrown", "failed error"),
    ])
    func unsuccessfulOutcomesGrantNothing(storeOutcome: String, expected: String) async {
        let store = FakeStoreClient()
        let helper = await readyHelper(store)
        store.purchaseResult = switch storeOutcome {
        case "unverified": .success(.unverified(FakeError.offline))
        case "cancelled": .success(.userCancelled)
        case "pending": .success(.pending)
        case "unknown": .success(.unknown)
        default: .failure(.offline)
        }

        let result = await helper.purchaseAndWait(TestProduct.yearly)

        #expect(label(result) == expected)
        #expect(!helper.isPurchasedAnyOf(TestProduct.all))
        #expect(store.finished.isEmpty)
        #expect(!helper.loadingInProgress)
        if case .failed(let failure) = result {
            #expect((failure.error != nil) == (storeOutcome == "unverified" || storeOutcome == "thrown"))
        }
    }

    @Test func purchaseOfAnUnfetchedProductFailsWithoutAskingTheStore() async {
        let store = FakeStoreClient()
        let helper = makeHelper(store)

        let result = await helper.purchaseAndWait(TestProduct.yearly)

        #expect(label(result) == "failed productNotFound")
        #expect(store.calls.isEmpty)
        #expect(!helper.loadingInProgress)
    }

    @Test func purchaseOfAProductTheStoreDoesNotKnowFails() async {
        let store = FakeStoreClient()
        store.productsResult = .success([FakeProduct(id: TestProduct.monthly.rawValue)])
        let helper = makeHelper(store)
        await helper.fetchProductsAndWait()

        let result = await helper.purchaseAndWait(TestProduct.yearly)

        #expect(label(result) == "failed productNotFound")
        #expect(!store.calls.contains { $0.hasPrefix("purchase") })
    }

    @Test func fireAndForgetPurchaseRunsTheSameCode() async {
        let store = FakeStoreClient()
        let helper = await readyHelper(store)
        let gate = Gate()
        store.purchaseGate = gate
        store.purchaseResult = .success(.verified(store.transaction(TestProduct.monthly.rawValue)))

        helper.purchase(TestProduct.monthly)
        #expect(helper.loadingInProgress)
        await settle(until: { store.calls.last == "purchase app.monthly" })
        gate.open()
        await settle(until: { !helper.loadingInProgress })

        #expect(!helper.loadingInProgress)
        #expect(helper.isPurchased(TestProduct.monthly))
        #expect(store.finished == [TestProduct.monthly.rawValue])
    }

    @Test func fireAndForgetPurchaseOfAnUnknownProductLeavesLoadingAlone() async {
        let store = FakeStoreClient()
        let helper = makeHelper(store)

        helper.purchase(TestProduct.monthly)

        #expect(!helper.loadingInProgress)
        await settle()
        #expect(store.calls.isEmpty)
    }
}

// MARK: - One operation at a time

@MainActor
@Suite struct OperationQueueTests {

    @Test func fireAndForgetCallsAreIgnoredWhileOneRuns() async {
        let store = FakeStoreClient()
        let gate = Gate()
        store.productsGate = gate
        store.productsResult = .success(allFakeProducts)
        let helper = makeHelper(store)

        helper.fetchProducts()
        #expect(helper.loadingInProgress)
        helper.syncPurchases()
        helper.fetchAndSync()
        helper.fetchProducts()
        await settle(until: { !store.calls.isEmpty })
        gate.open()
        await settle(until: { !helper.loadingInProgress })

        #expect(store.calls == ["products"])
        #expect(helper.productsFetched)
        #expect(!helper.purchasesSynced)
        #expect(!helper.loadingInProgress)
    }

    @Test func awaitableCallWaitsForARunningOneThenDoesItsWork() async {
        let store = FakeStoreClient()
        let productsGate = Gate()
        let entitlementsGate = Gate()
        store.productsGate = productsGate
        store.entitlementsGate = entitlementsGate
        store.productsResult = .success(allFakeProducts)
        store.entitlements = [(TestProduct.lifetime.rawValue, nil)]
        let helper = makeHelper(store)

        helper.fetchProducts()
        let sync = Task { await helper.syncPurchasesAndWait() }
        await settle(until: { helper.waitingOperationCountForTesting == 1 && store.calls == ["products"] })
        #expect(helper.waitingOperationCountForTesting == 1)
        #expect(store.calls == ["products"])

        productsGate.open()
        await settle(until: { store.calls == ["products", "entitlements"] })
        // handed over without a gap
        #expect(helper.loadingInProgress)
        #expect(helper.productsFetched)
        #expect(!helper.purchasesSynced)

        entitlementsGate.open()
        await sync.value
        #expect(!helper.loadingInProgress)
        #expect(helper.isPurchased(TestProduct.lifetime))
    }

    @Test func waitingCallsRunInCallOrder() async {
        let store = FakeStoreClient()
        let gate = Gate()
        store.productsGate = gate
        store.productsResult = .success(allFakeProducts)
        store.purchaseResult = .success(.verified(store.transaction(TestProduct.yearly.rawValue)))
        let helper = makeHelper(store)

        let fetch = Task { await helper.fetchProductsAndWait() }
        await settle(until: { store.calls == ["products"] })
        // queued before the product is known: looks it up once the fetch has run
        let purchase = Task { await helper.purchaseAndWait(TestProduct.yearly) }
        await settle(until: { helper.waitingOperationCountForTesting == 1 })
        let sync = Task { await helper.syncPurchasesAndWait() }
        await settle(until: { helper.waitingOperationCountForTesting == 2 })
        #expect(helper.waitingOperationCountForTesting == 2)

        gate.open()
        let fetched = await fetch.value
        let result = await purchase.value
        await sync.value

        #expect(fetched)
        #expect(label(result) == "purchased")
        #expect(store.calls == ["products", "purchase app.yearly", "entitlements"])
        #expect(helper.isPurchased(TestProduct.yearly))
        #expect(!helper.loadingInProgress)
        #expect(helper.waitingOperationCountForTesting == 0)
    }

    @Test func fireAndForgetCallDuringAHandOverIsIgnored() async {
        let store = FakeStoreClient()
        let gate = Gate()
        store.productsGate = gate
        let helper = makeHelper(store)

        helper.fetchProducts()
        let sync = Task { await helper.syncPurchasesAndWait() }
        await settle(until: { helper.waitingOperationCountForTesting == 1 && store.calls == ["products"] })
        gate.open()
        helper.syncPurchases() // still loading: ignored, as in 0.2.0
        await sync.value

        #expect(store.calls == ["products", "entitlements"])
    }

    @Test func fetchAndSyncAndWaitFetchesOnlyOnceButAlwaysSyncs() async {
        let store = FakeStoreClient()
        store.productsResult = .success(allFakeProducts)
        let helper = makeHelper(store)

        #expect(await helper.fetchAndSyncAndWait())
        #expect(await helper.fetchAndSyncAndWait())

        #expect(store.calls.filter { $0 == "products" }.count == 1)
        #expect(store.calls.filter { $0 == "entitlements" }.count == 2)
        #expect(helper.purchasesReady)
    }
}

// MARK: - Fetch and sync

@MainActor
@Suite struct FetchAndSyncTests {

    @Test func failedFetchDoesNotCountAsFetchedAndIsRetried() async {
        let store = FakeStoreClient()
        store.productsResult = .failure(.offline)
        let helper = makeHelper(store)

        helper.fetchProducts()
        await settle(until: { !helper.loadingInProgress })
        #expect(!helper.productsFetched)
        #expect(helper.storeProductForTesting(TestProduct.yearly.rawValue) == nil)

        helper.fetchAndSync()
        await settle(until: { !helper.loadingInProgress })
        #expect(store.calls.filter { $0 == "products" }.count == 2)
        #expect(!helper.productsFetched)
        #expect(helper.purchasesSynced)
        #expect(!helper.purchasesReady)

        store.productsResult = .success(allFakeProducts)
        #expect(await helper.fetchAndSyncAndWait())
        #expect(helper.productsFetched)
        #expect(helper.storeProductForTesting(TestProduct.yearly.rawValue)?.id == TestProduct.yearly.rawValue)
    }

    @Test func failedRefetchKeepsTheEarlierProducts() async {
        let store = FakeStoreClient()
        store.productsResult = .success(allFakeProducts)
        let helper = makeHelper(store)
        #expect(await helper.fetchProductsAndWait())

        store.productsResult = .failure(.offline)
        #expect(await helper.fetchProductsAndWait() == false)

        #expect(helper.productsFetched)
        #expect(helper.storeProductForTesting(TestProduct.monthly.rawValue) != nil)
    }

    @Test func syncListsEachProductOnceAndFinishesEveryTransaction() async {
        let store = FakeStoreClient()
        store.entitlements = [
            (TestProduct.yearly.rawValue, nil),
            (TestProduct.lifetime.rawValue, nil),
            (TestProduct.yearly.rawValue, nil),
        ]
        let helper = makeHelper(store)

        await helper.syncPurchasesAndWait()

        #expect(helper.purchasedProductIdsForTesting == [TestProduct.yearly.rawValue, TestProduct.lifetime.rawValue])
        #expect(store.finished.count == 3)
    }

    @Test func syncReplacesThePurchasedList() async {
        let store = FakeStoreClient()
        store.entitlements = [(TestProduct.yearly.rawValue, nil)]
        let helper = makeHelper(store)
        await helper.syncPurchasesAndWait()
        #expect(helper.isPurchased(TestProduct.yearly))

        store.entitlements = []
        helper.syncPurchases()
        await settle(until: { !helper.loadingInProgress })
        #expect(!helper.isPurchased(TestProduct.yearly))
    }

    @Test func notSyncedMeansNotPurchased() {
        let helper = makeHelper(FakeStoreClient())
        #expect(!helper.isPurchased(TestProduct.yearly))
        #expect(!helper.purchasesReady)
    }
}

// MARK: - Restore

@MainActor
@Suite struct RestoreTests {

    @Test func completedRestoreReportsWhetherAnythingIsOwned() async {
        let store = FakeStoreClient()
        let helper = makeHelper(store)

        #expect(label(await helper.restorePurchases()) == "completed false")

        store.entitlements = [(TestProduct.monthly.rawValue, nil)]
        #expect(label(await helper.restorePurchases()) == "completed true")
        #expect(helper.isPurchased(TestProduct.monthly))
        #expect(store.calls == ["appStoreSync", "entitlements", "appStoreSync", "entitlements"])
        #expect(!helper.loadingInProgress)
    }

    @Test func productsTheHelperDoesNotKnowDoNotCountAsOwned() async {
        let store = FakeStoreClient()
        store.entitlements = [("other.app.product", nil)]
        let helper = makeHelper(store)

        #expect(label(await helper.restorePurchases()) == "completed false")
    }

    @Test func cancelledSignInStillSyncsTheDevice() async {
        let store = FakeStoreClient()
        store.appStoreSyncError = StoreKitError.userCancelled
        store.entitlements = [(TestProduct.lifetime.rawValue, nil)]
        let helper = makeHelper(store)

        #expect(label(await helper.restorePurchases()) == "cancelled")
        #expect(store.calls == ["appStoreSync", "entitlements"])
        #expect(helper.purchasesSynced)
        #expect(helper.isPurchased(TestProduct.lifetime))
        #expect(!helper.loadingInProgress)
    }

    @Test func failedAppStoreSyncStillSyncsTheDevice() async {
        let store = FakeStoreClient()
        store.appStoreSyncError = FakeError.offline
        store.entitlements = [(TestProduct.lifetime.rawValue, nil)]
        let helper = makeHelper(store)

        let result = await helper.restorePurchases()

        #expect(label(result) == "failed")
        if case .failed(let error) = result {
            #expect(error as? FakeError == .offline)
        }
        #expect(store.calls == ["appStoreSync", "entitlements"])
        #expect(helper.isPurchased(TestProduct.lifetime))
    }

    @Test func otherStoreKitErrorsAreFailures() async {
        let store = FakeStoreClient()
        store.appStoreSyncError = StoreKitError.notAvailableInStorefront
        let helper = makeHelper(store)

        #expect(label(await helper.restorePurchases()) == "failed")
    }

    @Test func restoreWaitsForARunningOperation() async {
        let store = FakeStoreClient()
        let gate = Gate()
        store.productsGate = gate
        let helper = makeHelper(store)

        helper.fetchProducts()
        let restore = Task { await helper.restorePurchases() }
        await settle(until: { helper.waitingOperationCountForTesting == 1 && store.calls == ["products"] })
        #expect(store.calls == ["products"])
        gate.open()
        _ = await restore.value

        #expect(store.calls == ["products", "appStoreSync", "entitlements"])
        #expect(!helper.loadingInProgress)
    }
}

// MARK: - Intro offer eligibility

@MainActor
@Suite struct EligibilityTests {

    @Test func eligibilityNeedsFetchedProducts() async {
        let store = FakeStoreClient()
        store.eligibility = [TestProduct.yearly.rawValue: true]
        let helper = makeHelper(store)

        #expect(await helper.isEligibleForIntroOffer(TestProduct.yearly) == nil)
        #expect(store.calls.isEmpty)
    }

    @Test func eligibilityComesFromTheStore() async {
        let store = FakeStoreClient()
        store.productsResult = .success(allFakeProducts)
        store.eligibility = [TestProduct.yearly.rawValue: true, TestProduct.monthly.rawValue: false]
        let helper = makeHelper(store)
        await helper.fetchProductsAndWait()

        #expect(await helper.isEligibleForIntroOffer(TestProduct.yearly) == true)
        #expect(await helper.isEligibleForIntroOffer(TestProduct.monthly) == false)
        // not a subscription
        #expect(await helper.isEligibleForIntroOffer(TestProduct.lifetime) == nil)
        #expect(!helper.loadingInProgress)
    }

    @Test func fakeProductsAreNotStoreKitProducts() async {
        let store = FakeStoreClient()
        store.productsResult = .success(allFakeProducts)
        let helper = makeHelper(store)
        await helper.fetchProductsAndWait()

        #expect(helper.getProduct(TestProduct.yearly) == nil)
        #expect(helper.getFreeTrialOffer(TestProduct.yearly) == nil)
    }
}
