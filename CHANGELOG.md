# CHANGELOG

## 0.3.0 (2026-12-08)
* Add `purchaseAndWait(_:options:) async -> PurchaseResult`, a purchase that reports its outcome: `.purchased`, `.cancelled`, `.pending` or `.failed(PurchaseFailure)` (`.productNotFound`, `.unverified(error)`, `.error(error)`, `.unknownResult`). `purchase(_:options:)` now runs the same code and ignores the result.
* Add `isEligibleForIntroOffer(_:) async -> Bool?` (per subscription group; `nil` when the product is not fetched or not a subscription) and `getFreeTrialOffer(_:) -> Product.SubscriptionOffer?`.
* Add `restorePurchases() async -> RestoreResult`: runs `AppStore.sync()`, then syncs the purchases (also when the App Store sync was cancelled or failed) and reports `.completed(anyPurchased:)`, `.cancelled` or `.failed(error)`.
* Add awaitable `fetchProductsAndWait()`, `syncPurchasesAndWait()` and `fetchAndSyncAndWait()`. Called while another operation runs, an awaitable call waits for it and then does its work; waiting calls run in call order and `loadingInProgress` stays `true` until the last one ends. The existing calls still ignore a call made while `loadingInProgress` is `true`.
* Add `onPurchasesChangedExternally`, called on the main actor when the transaction updates listener changed the purchased products.
* Behaviour change: the transaction updates listener no longer grants a transaction that is revoked or refunded (`revocationDate`), expired (`expirationDate` in the past) or the old side of an upgrade (`isUpgraded`). For such a transaction it asks the store's current entitlements whether its product is still owned, and removes that one product only if not: a subscription in its billing grace period, an older renewal arriving after a newer one, or an upgrade's old side arriving after the new one keep the product. The check runs outside the line of operations (it does not set `loadingInProgress` or `purchasesSynced`, and never adds a product), and its answer is dropped if a sync or a purchase changed the purchased products meanwhile. The removal applies also with `grantExternalEntitlements: false`: that flag keeps the listener from granting, while a removal only drops what the store confirms is no longer owned, as the next `syncPurchases()` would.
* Fix `fetchProducts()` marking products as fetched when the fetch failed, so `fetchAndSync()` never retried it and `getProduct()` returned `nil` until relaunch. A failed fetch now leaves `productsFetched` and any earlier products as they were.
* Fix the transaction updates listener running on after `PurchaseHelper` was deallocated, until the next transaction arrived. It stops when the helper goes away.
* Fix syncing purchases listing the same product id twice when the store has two entitlements for it.
* Add macOS 13 to the package platforms so the tests run with `swift test` on the Mac, and a test target with the StoreKit calls behind an internal seam.

## 0.2.0 (2026-03-16)
* Update to Swift 6
* Add method `isPurchasedAnyOf(_ products: some Collection<ProductRepresentable>)`
* Fix `purchase()` not resetting `loadingInProgress` when product is not found
* Fix `listenForTransactionUpdates` never delivering external transaction updates
* Remove redundant `DispatchQueue.main.async` dispatch (class is `@MainActor`)

## 0.1.4 (2024-11-04)
* Add `grantExternalEntitlements` to constructor, so we can choose whether to give entitlements to purchases verified from outside the app.

## 0.1.3 (2024-10-31)
* Verified transactions updated from outside the app are now added to purchasedProductIds.

## 0.1.2 (2024-10-18)
* Better use of async context, `fetchAndSync()` significantly faster as a result.
* Improve documentation and examples in README.md 

## 0.1.1 (2024-10-17)
* Ensure functions intended to be public are indeed public :)
* Add `autoFinishTransactions` option to init.
* Improve documentation and examples in README.md 

## 0.1.0 (2024-10-17)
* Initial Release

