import Foundation
import StoreKit
import os
@testable import StoreKitHelper

struct FakeProduct: StoreProduct {
    let id: String
}

enum FakeError: Error {
    case offline
}

/// A gate a fake call waits at until the test opens it.
@MainActor
final class Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }
}

/// The App Store as the tests want it. Every call is logged in order; a call can be held at a gate.
@MainActor
final class FakeStoreClient: StoreClient {
    var productsResult: Result<[FakeProduct], FakeError> = .success([])
    var entitlements: [(id: String, expiration: Date?)] = []
    var purchaseResult: Result<StorePurchaseResult, FakeError> = .success(.userCancelled)
    var purchaseGrantsEntitlement = true
    var appStoreSyncError: (any Error)?
    var eligibility: [String: Bool] = [:]

    var productsGate: Gate?
    var entitlementsGate: Gate?
    /// Holds only the next `currentEntitlements()` call.
    var nextEntitlementsGate: Gate?
    var purchaseGate: Gate?

    private(set) var calls: [String] = []
    private(set) var finished: [String] = []

    nonisolated let updates: AsyncStream<StoreTransaction>
    nonisolated let updatesContinuation: AsyncStream<StoreTransaction>.Continuation
    nonisolated let updatesTerminated = OSAllocatedUnfairLock(initialState: false)

    init() {
        (updates, updatesContinuation) = AsyncStream.makeStream(of: StoreTransaction.self)
        updatesContinuation.onTermination = { [updatesTerminated] _ in
            updatesTerminated.withLock { $0 = true }
        }
    }

    func transaction(_ productId: String, revoked: Bool = false, expiration: Date? = nil, upgraded: Bool = false) -> StoreTransaction {
        StoreTransaction(
            productId: productId,
            revocationDate: revoked ? Date(timeIntervalSinceNow: -60) : nil,
            expirationDate: expiration,
            isUpgraded: upgraded,
            finish: { [weak self] in await self?.recordFinish(productId) }
        )
    }

    private func recordFinish(_ productId: String) {
        finished.append(productId)
    }

    // MARK: StoreClient

    func products(for productIds: [String]) async throws -> [any StoreProduct] {
        calls.append("products")
        await productsGate?.wait()
        return try productsResult.get()
    }

    func currentEntitlements() async -> [StoreTransaction] {
        calls.append("entitlements")
        // the answer is what the store holds when asked, even if it is delivered later
        let answer = entitlements.map { transaction($0.id, expiration: $0.expiration) }
        if let gate = nextEntitlementsGate {
            nextEntitlementsGate = nil
            await gate.wait()
        }
        await entitlementsGate?.wait()
        return answer
    }

    func purchase(_ product: any StoreProduct, options: Set<Product.PurchaseOption>) async throws -> StorePurchaseResult {
        calls.append("purchase \(product.id)")
        await purchaseGate?.wait()
        let result = try purchaseResult.get()
        if case .verified(let transaction) = result, purchaseGrantsEntitlement {
            entitlements.append((transaction.productId, nil))
        }
        return result
    }

    func isEligibleForIntroOffer(_ product: any StoreProduct) async -> Bool? {
        calls.append("eligibility \(product.id)")
        return eligibility[product.id]
    }

    func syncWithAppStore() async throws {
        calls.append("appStoreSync")
        if let appStoreSyncError {
            throw appStoreSyncError
        }
    }

    nonisolated func transactionUpdates() -> AsyncStream<StoreTransaction> {
        updates
    }
}

/// Lets main-actor tasks run until `condition` holds (or gives up).
@MainActor
func settle(until condition: () -> Bool = { false }, maxYields: Int = 200) async {
    for _ in 0..<maxYields {
        if condition() { return }
        await Task.yield()
    }
}
