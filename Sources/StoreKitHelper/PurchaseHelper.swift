//
//  PurchaseHelper.swift
//  StoreKitHelper
//
//  Created by Marcel Vojtkovszky on 2024-10-17.
//

import Foundation
import StoreKit
import Combine

@MainActor
public class PurchaseHelper: ObservableObject {

    /// Indicated if products have been fetched (if `fetchProducts` or `fetchAndSync` has been called yet and the fetch succeeded)
    @Published private(set) public var productsFetched: Bool = false
    /// Indicated if purchases have been synced (if `syncPurchases` or `fetchAndSync` has been called yet)
    @Published private(set) public var purchasesSynced: Bool = false
    /// Indicates if we have all products and purchases fetched, in practice meaning we can safely use all the methods
    public var purchasesReady: Bool {
        return productsFetched && purchasesSynced
    }
    /// Is `true` whenever products are fetching, syncyng purchases is in progress, purchase or restore is in progress - but only one of those at once
    @Published private(set) public var loadingInProgress: Bool = false

    /// Called on the main actor after the transaction updates listener changed which products are purchased:
    /// a transaction from outside the app was granted (another device, an approved Ask to Buy, a renewal after the app's last sync),
    /// or a product was removed because an update no longer granted access (refunded, revoked, expired, upgraded away)
    /// and the store's current entitlements confirmed it is no longer owned.
    /// Not called for changes made by the helper's own calls (fetch, sync, purchase, restore), nor when an update changes nothing.
    public var onPurchasesChangedExternally: (@MainActor () -> Void)?

    @Published private var purchasedProductIds: [String] = [] // active purchases
    /// Bumped whenever the purchased list is set from an answer: a sync, a verified purchase, a listener grant.
    /// The listener's ownership check compares it across its await to tell that its answer may be stale.
    private var purchasedProductIdsVersion = 0
    @Published private var products: [any StoreProduct] = [] // StoreKit products

    private let allProductIds: [String]
    private let autoFinishTransactions: Bool
    private let grantExternalEntitlements: Bool
    private let storeClient: any StoreClient
    private var listenerTask: Task<Void, Never>?
    /// Awaitable calls waiting for the running operation to end, in call order
    private var waitingOperations: [CheckedContinuation<Void, Never>] = []


    /// Initialize helper
    /// - Parameters:
    ///   - products: all product ids supported by the app.
    ///   - autoFinishTransactions: call `Transaction.finish()` on verified transactions. `true` by default. Let it be unless you verify your transaction on own backend.
    ///   - grantExternalEntitlements: will mark product as purchased if it originated from transaction updates for verified transactions.
    ///     Independent of this flag, when an update no longer grants access (refunded, revoked, expired, upgraded away), the helper asks the store's
    ///     current entitlements whether its product is still owned (a renewal, the billing grace period, the new side of an upgrade) and removes it only if not.
    public convenience init(
        products: [ProductRepresentable],
        autoFinishTransactions: Bool = true,
        grantExternalEntitlements: Bool = true
    ) {
        self.init(
            productIds: products.map { $0.getId() },
            autoFinishTransactions: autoFinishTransactions,
            grantExternalEntitlements: grantExternalEntitlements,
            storeClient: StoreKitCommunicator()
        )
    }

    internal init(
        productIds: [String],
        autoFinishTransactions: Bool,
        grantExternalEntitlements: Bool,
        storeClient: any StoreClient
    ) {
        self.allProductIds = productIds
        self.autoFinishTransactions = autoFinishTransactions
        self.grantExternalEntitlements = grantExternalEntitlements
        self.storeClient = storeClient

        let updates = storeClient.transactionUpdates()
        self.listenerTask = Task { [weak self] in
            // listen for updates outside of the app
            for await transaction in updates {
                guard let self else { return }
                await self.handleTransactionUpdate(transaction)
            }
        }
    }

    deinit {
        listenerTask?.cancel()
    }

    /// Determine if any of the given products has been purchased
    public func isPurchasedAnyOf(_ products: any Collection<ProductRepresentable>) -> Bool {
        guard purchasesSynced else {
            print("PurchaseHelper purchases not synced yet. Call syncPurchases() first")
            return false
        }
        return products.contains(where: { purchasedProductIds.contains($0.getId()) })
    }

    /// Determine if a given product has been purchased.
    public func isPurchased(_ product: ProductRepresentable) -> Bool {
        return isPurchasedAnyOf([product])
    }

    /// Get `StoreKit`product for given app product.
    /// Make sure `fetchAndSync` or `fetchProducts` is called before that
    public func getProduct(_ product: ProductRepresentable) -> Product? {
        return storeProduct(for: product.getId()) as? Product
    }

    /// The free-trial introductory offer of a subscription product, or `nil` when the product is not fetched,
    /// is not a subscription, or its introductory offer is not a free trial (pay as you go, pay up front).
    /// Whether the user can still have it is `isEligibleForIntroOffer(_:)`.
    public func getFreeTrialOffer(_ product: ProductRepresentable) -> Product.SubscriptionOffer? {
        guard let offer = getProduct(product)?.subscription?.introductoryOffer, offer.paymentMode == .freeTrial else {
            return nil
        }
        return offer
    }

    /// Whether the user can have the introductory offer (free trial or discounted price) of a subscription product.
    /// Eligibility is per subscription group: a user who had an introductory offer of any product in the group,
    /// or who subscribed to any product in it before, is not eligible for any introductory offer in that group.
    /// - Returns: `nil` when the product is not fetched (call `fetchProducts` or `fetchAndSync` first) or is not an auto-renewable subscription.
    ///   Does not wait for a running operation and does not change `loadingInProgress`.
    public func isEligibleForIntroOffer(_ product: ProductRepresentable) async -> Bool? {
        guard let storeProduct = storeProduct(for: product.getId()) else {
            return nil
        }
        return await storeClient.isEligibleForIntroOffer(storeProduct)
    }

    // MARK: - Fire-and-forget calls

    /// Will initialize and handle fetching products and syncing purchases.
    /// Suggested to call this when view appears as it will guarantee as it will result in `productsFetched` and `purchasesSynced` being true.
    /// Note: Products will not be fetched if already fetched before, but purchases will always be re-evaluated.
    /// Ignored while `loadingInProgress` is `true`; `fetchAndSyncAndWait()` waits instead.
    public func fetchAndSync() {
        guard !loadingInProgress else {
            print("PurchaseHelper loading is in progress, fetchAndSync() ignored")
            return
        }

        print("PurchaseHelper fetchAndSync()")
        self.loadingInProgress = true
        Task {
            await self.performFetchAndSync()
            self.endOperation()
        }
    }

    /// Fetches products from the store. You can then retrieve a product by calling `getProduct()`
    /// - While the process is in progress, `loadingInProgress` will be `true`
    /// - Ignored while `loadingInProgress` is `true`; `fetchProductsAndWait()` waits instead.
    public func fetchProducts() {
        guard !loadingInProgress else {
            print("PurchaseHelper loading is in progress, fetchProducts() ignored")
            return
        }

        print("PurchaseHelper fetchProducts()")
        self.loadingInProgress = true
        Task {
            await self.performFetchProducts()
            self.endOperation()
        }
    }

    /// Synch owned purchases (entitlements) from the store
    /// - While the process is in progress, `loadingInProgress` will be `true`
    /// - Ignored while `loadingInProgress` is `true`; `syncPurchasesAndWait()` waits instead.
    public func syncPurchases() {
        guard !loadingInProgress else {
            print("PurchaseHelper loading is in progress, syncPurchases() ignored")
            return
        }

        print("PurchaseHelper syncPurchases()")
        self.loadingInProgress = true
        Task {
            await self.performSyncPurchases()
            self.endOperation()
        }
    }

    /// Init purchase of a given product, with optionally provided `options`
    /// - While the process is in progress, `loadingInProgress` will be `true`
    /// - Ignored while `loadingInProgress` is `true`. Use `purchaseAndWait(_:options:)` to learn the outcome.
    public func purchase(_ product: ProductRepresentable, options: Set<Product.PurchaseOption> = []) {
        guard !loadingInProgress else {
            print("PurchaseHelper loading is in progress, purchase() ignored")
            return
        }
        guard storeProduct(for: product.getId()) != nil else {
            print("PurchaseHelper no product found with id \(product.getId())")
            return
        }

        self.loadingInProgress = true
        Task {
            _ = await self.performPurchase(product, options: options)
            self.endOperation()
        }
    }

    // MARK: - Awaitable calls
    //
    // Each of these runs one operation, like the calls above, and keeps `loadingInProgress` `true` while it runs.
    // Called while another operation is running (from either kind of call), it waits for that one to end and
    // then does its own work: it never returns without having done it. Waiting calls run one after another in the
    // order they were made, and `loadingInProgress` stays `true` until the last one ends.
    // A fire-and-forget call made in the meantime is ignored, as before.
    // Cancelling the calling task does not take a waiting call out of the line.

    /// Fetches products from the store and returns when done. Unlike `fetchAndSync`, always fetches.
    /// - Returns: `true` when the fetch succeeded (`productsFetched` is then `true`).
    @discardableResult
    public func fetchProductsAndWait() async -> Bool {
        await beginOperation()
        defer { endOperation() }
        print("PurchaseHelper fetchProductsAndWait()")
        return await performFetchProducts()
    }

    /// Syncs owned purchases (entitlements) from the device's StoreKit and returns when done.
    /// Does not contact the App Store for a sign-in; for that use `restorePurchases()`.
    public func syncPurchasesAndWait() async {
        await beginOperation()
        defer { endOperation() }
        print("PurchaseHelper syncPurchasesAndWait()")
        await performSyncPurchases()
    }

    /// Same as `fetchAndSync()` (products only if not fetched yet, purchases always), returning when done.
    /// - Returns: `purchasesReady`
    @discardableResult
    public func fetchAndSyncAndWait() async -> Bool {
        await beginOperation()
        defer { endOperation() }
        print("PurchaseHelper fetchAndSyncAndWait()")
        await performFetchAndSync()
        return purchasesReady
    }

    /// Purchases a product and reports the outcome. Updates the purchased products and finishes the transaction
    /// (under `autoFinishTransactions`) the same way `purchase(_:options:)` does.
    /// The product must be fetched; when called while a fetch is running, it waits for it and then looks the product up.
    public func purchaseAndWait(_ product: ProductRepresentable, options: Set<Product.PurchaseOption> = []) async -> PurchaseResult {
        await beginOperation()
        defer { endOperation() }
        return await performPurchase(product, options: options)
    }

    /// Restore purchases: asks the App Store to sync (`AppStore.sync()`, may ask the user to sign in), then syncs the purchases.
    /// The purchases on the device are synced also when the App Store sync was cancelled or failed.
    /// Use it only behind an explicit "Restore purchases" button; for everything else `syncPurchases` is enough.
    public func restorePurchases() async -> RestoreResult {
        await beginOperation()
        defer { endOperation() }
        print("PurchaseHelper restorePurchases()")

        var appStoreError: (any Error)?
        do {
            try await storeClient.syncWithAppStore()
        } catch {
            print("PurchaseHelper App Store sync failed: \(error)")
            appStoreError = error
        }
        await performSyncPurchases()

        guard let appStoreError else {
            return .completed(anyPurchased: allProductIds.contains(where: purchasedProductIds.contains))
        }
        if let storeKitError = appStoreError as? StoreKitError, case .userCancelled = storeKitError {
            return .cancelled
        }
        return .failed(appStoreError)
    }

    // MARK: - One operation at a time

    /// Waits until no operation runs, then marks this one as running.
    private func beginOperation() async {
        if !loadingInProgress {
            loadingInProgress = true
            return
        }
        // the operation that ends hands over to us without clearing `loadingInProgress`
        await withCheckedContinuation { continuation in
            waitingOperations.append(continuation)
        }
    }

    /// Hands over to the next waiting operation, or clears `loadingInProgress`.
    private func endOperation() {
        if waitingOperations.isEmpty {
            loadingInProgress = false
        } else {
            waitingOperations.removeFirst().resume()
        }
    }

    // MARK: - Operations (run while `loadingInProgress` is held)

    private func performFetchAndSync() async {
        let willFetchProducts = !productsFetched
        let productIds = allProductIds
        let storeClient = self.storeClient

        async let fetchTask: [any StoreProduct]? = willFetchProducts ? Self.fetch(productIds: productIds, from: storeClient) : nil
        async let syncTask: [StoreTransaction] = storeClient.currentEntitlements()

        let fetchedProducts = await fetchTask
        let entitlements = await syncTask

        if let fetchedProducts {
            applyFetchedProducts(fetchedProducts)
        }
        await applyEntitlements(entitlements)
    }

    @discardableResult
    private func performFetchProducts() async -> Bool {
        guard let fetchedProducts = await Self.fetch(productIds: allProductIds, from: storeClient) else {
            // keep what an earlier fetch brought and leave `productsFetched` as it is, so the next fetch retries
            return false
        }
        applyFetchedProducts(fetchedProducts)
        return true
    }

    private func performSyncPurchases() async {
        await applyEntitlements(await storeClient.currentEntitlements())
    }

    private func performPurchase(_ product: ProductRepresentable, options: Set<Product.PurchaseOption>) async -> PurchaseResult {
        print("PurchaseHelper purchase \(product.getId())")
        guard let storeProduct = storeProduct(for: product.getId()) else {
            print("PurchaseHelper no product found with id \(product.getId())")
            return .failed(.productNotFound)
        }

        let result: StorePurchaseResult
        do {
            result = try await storeClient.purchase(storeProduct, options: options)
        } catch {
            print("PurchaseHelper failed: \(error)")
            return .failed(.error(error))
        }

        switch result {
        case .verified(let transaction):
            print("PurchaseHelper transaction verified for \(transaction.productId)")
            if autoFinishTransactions {
                await transaction.finish()
            }
            if !purchasedProductIds.contains(transaction.productId) {
                purchasedProductIds.append(transaction.productId)
            }
            // also when it was already listed: a removal check started before this purchase must not undo it
            purchasedProductIdsVersion += 1
            return .purchased
        case .unverified(let error):
            print("PurchaseHelper transaction unverified: \(error)")
            return .failed(.unverified(error))
        case .userCancelled:
            print("PurchaseHelper user canceled the purchase")
            return .cancelled
        case .pending:
            print("PurchaseHelper purchase pending")
            return .pending
        case .unknown:
            print("PurchaseHelper encountered an unknown purchase result")
            return .failed(.unknownResult)
        }
    }

    // MARK: - Applying results

    private nonisolated static func fetch(productIds: [String], from storeClient: any StoreClient) async -> [any StoreProduct]? {
        do {
            let products = try await storeClient.products(for: productIds)
            print("PurchaseHelper products have been fetched \(products.map { $0.id })")
            return products
        } catch {
            print("PurchaseHelper Error fetching products: \(error)")
            return nil
        }
    }

    private func applyFetchedProducts(_ fetchedProducts: [any StoreProduct]) {
        products = fetchedProducts
        productsFetched = true
    }

    private func applyEntitlements(_ entitlements: [StoreTransaction]) async {
        var newPurchasedProductIds: [String] = []
        for transaction in entitlements {
            if autoFinishTransactions {
                await transaction.finish()
            }
            if !newPurchasedProductIds.contains(transaction.productId) {
                newPurchasedProductIds.append(transaction.productId)
            }
        }
        print("PurchaseHelper syncPurchases complete, purchased products: \(newPurchasedProductIds)")
        purchasedProductIds = newPurchasedProductIds
        purchasedProductIdsVersion += 1
        purchasesSynced = true
    }

    /// A verified transaction from `Transaction.updates`. Runs outside the line of operations: it never sets
    /// `loadingInProgress` or `purchasesSynced`, and it only ever touches the entry of the transaction's own product.
    internal func handleTransactionUpdate(_ transaction: StoreTransaction) async {
        defer { handledTransactionUpdatesForTesting += 1 }
        if autoFinishTransactions {
            await transaction.finish()
        }
        let productId = transaction.productId

        if transaction.grantsAccess(now: Date()) {
            guard grantExternalEntitlements, !purchasedProductIds.contains(productId) else {
                return
            }
            purchasedProductIds.append(productId)
            purchasedProductIdsVersion += 1
            onPurchasesChangedExternally?()
            return
        }

        // This transaction no longer grants access, but that does not mean the product is no longer owned:
        // a subscription in its billing grace period is still entitled although its last transaction expired,
        // an older unfinished renewal can arrive after a newer one, and an upgrade's old side after the new one.
        // So only the store's current entitlements decide, and only for a product that is listed now.
        guard purchasedProductIds.contains(productId) else {
            return
        }
        print("PurchaseHelper transaction for \(productId) no longer grants access, checking current entitlements")
        let versionBeforeCheck = purchasedProductIdsVersion
        let stillOwned = await storeClient.currentEntitlements().contains { $0.productId == productId }

        // Other work may have run during that await (the listener itself handles one update at a time):
        // - A sync (fetchAndSync, syncPurchases, restore, their awaitable forms) that set the list during the await
        //   read the store itself, possibly later than we did: its list stands and our answer is dropped.
        //   A sync that sets the list after this point replaces the whole list from the store anyway.
        // - A verified purchase that completed during the await bumps the version even when its product was
        //   already listed, so a stale "not owned" can never undo it. A purchase that completes after this point
        //   adds its product back after our removal.
        // - A purchase that did not complete, or a fetch, does not touch the list, so our answer still holds.
        // Dropping an answer only keeps the product until the next sync, it never takes it away.
        guard purchasedProductIdsVersion == versionBeforeCheck else {
            print("PurchaseHelper purchases changed while checking \(productId), keeping the newer state")
            return
        }
        guard !stillOwned else {
            print("PurchaseHelper \(productId) is still owned")
            return
        }
        print("PurchaseHelper \(productId) is no longer owned")
        purchasedProductIds.removeAll { $0 == productId }
        onPurchasesChangedExternally?()
    }

    private func storeProduct(for productId: String) -> (any StoreProduct)? {
        guard productsFetched else {
            print("PurchaseHelper products not fetched yet. Call fetchProducts() first")
            return nil
        }
        return products.first { $0.id == productId }
    }

    // MARK: - Test access

    internal private(set) var handledTransactionUpdatesForTesting = 0
    internal var purchasedProductIdsForTesting: [String] { purchasedProductIds }
    internal var waitingOperationCountForTesting: Int { waitingOperations.count }
    internal func storeProductForTesting(_ productId: String) -> (any StoreProduct)? { storeProduct(for: productId) }
}
