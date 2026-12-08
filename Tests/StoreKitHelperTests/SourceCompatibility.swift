// Compile-only: the 0.2.0 call shapes of the studio's apps (Poo Patrol, and Fluid Patrol before it moves to the
// 0.3.0 API) must keep type-checking, in synchronous code and inside a `Task`, without `await`.
// Nothing here runs; the public init would start a real StoreKit listener.
// Plain import on purpose: only the public API is visible in this file.

import Combine
import StoreKit
import StoreKitHelper
import SwiftUI

private enum AppProduct: String, CaseIterable, ProductRepresentable {
    case monthly = "app.monthly"
    case yearly = "app.yearly"

    func getId() -> String { rawValue }

    // Fluid Patrol's ProProduct.all
    static var all: [any ProductRepresentable] { allCases.map { $0 } }
}

// Poo Patrol: PurchaseHelper+Extensions.swift
extension PurchaseHelper {
    fileprivate func hasPremiumForCompatibilityCheck() -> Bool {
        for product in AppProduct.allCases {
            if self.isPurchased(product) {
                return true
            }
        }
        return false
    }
}

// Poo Patrol: PooPatrolApp.swift, MainView.swift, PurchaseProView.swift, PreferencesView.swift
@available(iOS 17, macOS 14, *)
private struct CompatibilityAppShell: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var purchaseHelper = PurchaseHelper(products: AppProduct.allCases)

    var body: some View {
        CompatibilityPaywall()
            .environmentObject(purchaseHelper)
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    purchaseHelper.fetchAndSync()
                }
            }
    }
}

@available(iOS 17, macOS 14, *)
private struct CompatibilityPaywall: View {
    @EnvironmentObject var purchaseHelper: PurchaseHelper

    var body: some View {
        VStack {
            if let product = purchaseHelper.getProduct(AppProduct.yearly) {
                Text(product.displayName)
                Text(product.displayPrice)
            }
            Button("Buy") {
                if !purchaseHelper.loadingInProgress {
                    purchaseHelper.purchase(AppProduct.yearly)
                }
            }
            .disabled(purchaseHelper.loadingInProgress)
            Button("Restore") {
                purchaseHelper.syncPurchases()
            }
            Button("Debug") {
                purchaseHelper.objectWillChange.send()
            }
        }
        .onChange(of: purchaseHelper.purchasesReady) { _, newValue in
            _ = newValue && !purchaseHelper.hasPremiumForCompatibilityCheck()
        }
        .onChange(of: purchaseHelper.loadingInProgress) { _, _ in
            _ = purchaseHelper.hasPremiumForCompatibilityCheck()
        }
        .onChange(of: purchaseHelper.isPurchased(AppProduct.monthly)) { _, _ in }
    }
}

@available(iOS 17, macOS 14, *)
#Preview {
    CompatibilityPaywall()
        .environmentObject(PurchaseHelper(products: []))
}

@MainActor
private func compatibilitySynchronousCalls() {
    let helper = PurchaseHelper(products: AppProduct.allCases, autoFinishTransactions: true, grantExternalEntitlements: false)
    let _: Bool = helper.productsFetched
    let _: Bool = helper.purchasesSynced
    let _: Bool = helper.purchasesReady
    let _: Bool = helper.loadingInProgress
    let _: Bool = helper.isPurchased(AppProduct.yearly)
    let _: Bool = helper.isPurchasedAnyOf(AppProduct.all)
    let _: Product? = helper.getProduct(AppProduct.yearly)
    helper.fetchAndSync()
    helper.fetchProducts()
    helper.syncPurchases()
    helper.purchase(AppProduct.yearly)
    helper.purchase(AppProduct.yearly, options: [.appAccountToken(UUID())])
}

/// The same calls in an async context, where an `async` overload under an existing name would demand `await`.
@MainActor
private func compatibilityCallsInTask(_ helper: PurchaseHelper) {
    Task {
        helper.fetchAndSync()
        helper.fetchProducts()
        helper.syncPurchases()
        helper.purchase(AppProduct.monthly)
        helper.purchase(AppProduct.monthly, options: [])
        _ = helper.isPurchased(AppProduct.monthly)
        _ = helper.isPurchasedAnyOf(AppProduct.all)
        _ = helper.getProduct(AppProduct.monthly)
        _ = helper.purchasesReady
        helper.objectWillChange.send()
    }
}

/// Fluid Patrol's StoreKitProStore as of 0.2.0: an async seam over the library, observing `objectWillChange`.
@MainActor
private final class CompatibilityProStore {
    private let helper = PurchaseHelper(products: AppProduct.allCases)
    private var observation: AnyCancellable?

    init() {
        observation = helper.objectWillChange.sink { _ in }
    }

    func entitlement() async -> Bool? {
        while helper.loadingInProgress {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        helper.syncPurchases()
        guard helper.purchasesSynced else { return nil }
        return helper.isPurchasedAnyOf(AppProduct.all)
    }

    func offers() async -> String? {
        if !helper.productsFetched {
            helper.fetchProducts()
        }
        guard let product = helper.productsFetched ? helper.getProduct(AppProduct.yearly) : nil else { return nil }
        if let subscription = product.subscription {
            _ = await subscription.isEligibleForIntroOffer
        }
        return product.displayPrice
    }
}
