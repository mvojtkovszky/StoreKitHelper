//
//  PurchaseResult.swift
//  StoreKitHelper
//
//  Created by Marcel Vojtkovszky on 2026-12-08.
//

/// Outcome of `PurchaseHelper.purchaseAndWait(_:options:)`
public enum PurchaseResult: Sendable {
    /// The purchase went through and its transaction is verified. The product now counts as purchased.
    case purchased
    /// The user dismissed the purchase sheet.
    case cancelled
    /// The purchase waits for approval (Ask to Buy, strong customer authentication).
    /// If it is approved later, the transaction arrives through the transaction updates listener
    /// (see `grantExternalEntitlements` and `onPurchasesChangedExternally`).
    case pending
    /// The purchase did not go through. See `PurchaseFailure` for why.
    case failed(PurchaseFailure)
}

/// Why a purchase failed
public enum PurchaseFailure: Sendable {
    /// The product was not among the fetched products (not fetched yet, the fetch failed, or the id is unknown to the store).
    case productNotFound
    /// The App Store returned a transaction that failed verification. The product is not granted.
    case unverified(any Error)
    /// `Product.purchase()` threw, for example because the store could not be reached.
    case error(any Error)
    /// StoreKit returned a purchase result this version of the library does not know.
    case unknownResult

    /// The underlying error, where there is one
    public var error: (any Error)? {
        switch self {
        case .unverified(let error), .error(let error):
            return error
        case .productNotFound, .unknownResult:
            return nil
        }
    }
}

/// Outcome of `PurchaseHelper.restorePurchases()`
public enum RestoreResult: Sendable {
    /// The App Store sync finished and the purchases were synced.
    /// `anyPurchased` tells if any of the helper's products is purchased afterwards.
    case completed(anyPurchased: Bool)
    /// The user cancelled the App Store sign-in. The purchases already on the device were still synced.
    case cancelled
    /// The App Store sync failed, for example offline. The purchases already on the device were still synced.
    case failed(any Error)
}
