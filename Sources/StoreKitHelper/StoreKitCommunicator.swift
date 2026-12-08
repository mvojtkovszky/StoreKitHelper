//
//  StoreKitCommunicator.swift
//  StoreKitHelper
//
//  Created by Marcel Vojtkovszky on 2024-10-17.
//

import Foundation
import StoreKit

/// A product as the helper sees it. StoreKit's `Product` conforms; tests use their own values.
internal protocol StoreProduct: Sendable {
    var id: String { get }
}

extension Product: StoreProduct {}

/// The parts of a verified transaction the helper decides on, plus a way to finish it.
internal struct StoreTransaction: Sendable {
    let productId: String
    let revocationDate: Date?
    let expirationDate: Date?
    let isUpgraded: Bool
    let finish: @Sendable () async -> Void

    init(
        productId: String,
        revocationDate: Date? = nil,
        expirationDate: Date? = nil,
        isUpgraded: Bool = false,
        finish: @escaping @Sendable () async -> Void = {}
    ) {
        self.productId = productId
        self.revocationDate = revocationDate
        self.expirationDate = expirationDate
        self.isUpgraded = isUpgraded
        self.finish = finish
    }

    /// `false` when the transaction was refunded or revoked, its subscription period has ended, or it is the old side of an upgrade.
    func grantsAccess(now: Date) -> Bool {
        if revocationDate != nil || isUpgraded {
            return false
        }
        if let expirationDate, expirationDate <= now {
            return false
        }
        return true
    }
}

/// What `Product.purchase()` returned, with the verified transaction reduced to `StoreTransaction`.
internal enum StorePurchaseResult: Sendable {
    case verified(StoreTransaction)
    case unverified(any Error)
    case userCancelled
    case pending
    case unknown
}

/// Every call the helper makes to the App Store. `StoreKitCommunicator` is the real one; tests use a fake.
internal protocol StoreClient: Sendable {
    /// Throws when the store could not be reached.
    func products(for productIds: [String]) async throws -> [any StoreProduct]
    /// The verified transactions in `Transaction.currentEntitlements`, unfinished.
    func currentEntitlements() async -> [StoreTransaction]
    func purchase(_ product: any StoreProduct, options: Set<Product.PurchaseOption>) async throws -> StorePurchaseResult
    /// `nil` when the product is not an auto-renewable subscription.
    func isEligibleForIntroOffer(_ product: any StoreProduct) async -> Bool?
    /// `AppStore.sync()`
    func syncWithAppStore() async throws
    /// The verified transactions from `Transaction.updates`, unfinished. Cancelling the consumer ends the stream.
    func transactionUpdates() -> AsyncStream<StoreTransaction>
}

final internal class StoreKitCommunicator: StoreClient {

    func products(for productIds: [String]) async throws -> [any StoreProduct] {
        return try await Product.products(for: productIds)
    }

    func currentEntitlements() async -> [StoreTransaction] {
        var transactions: [StoreTransaction] = []
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result {
                transactions.append(Self.storeTransaction(transaction))
            }
        }
        return transactions
    }

    func purchase(_ product: any StoreProduct, options: Set<Product.PurchaseOption>) async throws -> StorePurchaseResult {
        guard let product = product as? Product else {
            return .unknown
        }
        let result = try await product.purchase(options: options)
        switch result {
        case .success(.verified(let transaction)):
            return .verified(Self.storeTransaction(transaction))
        case .success(.unverified(_, let error)):
            return .unverified(error)
        case .userCancelled:
            return .userCancelled
        case .pending:
            return .pending
        @unknown default:
            return .unknown
        }
    }

    func isEligibleForIntroOffer(_ product: any StoreProduct) async -> Bool? {
        guard let subscription = (product as? Product)?.subscription else {
            return nil
        }
        return await subscription.isEligibleForIntroOffer
    }

    func syncWithAppStore() async throws {
        try await AppStore.sync()
    }

    func transactionUpdates() -> AsyncStream<StoreTransaction> {
        AsyncStream { continuation in
            let task = Task {
                for await result in Transaction.updates {
                    if case .verified(let transaction) = result {
                        print("PurchaseHelper transaction updated outside the app: \(transaction.productID)")
                        continuation.yield(Self.storeTransaction(transaction))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private static func storeTransaction(_ transaction: Transaction) -> StoreTransaction {
        StoreTransaction(
            productId: transaction.productID,
            revocationDate: transaction.revocationDate,
            expirationDate: transaction.expirationDate,
            isUpgraded: transaction.isUpgraded,
            finish: { await transaction.finish() }
        )
    }
}
