# StoreKitHelper

A lightweight StoreKit2 wrapper designed to simplify purchases with SwiftUI.

## How do I get started

1. Define your in-app purchases (IAPs) or subscriptions by conforming to the `ProductRepresentable` protocol, for example:

```swift
enum AppProduct: String, CaseIterable, ProductRepresentable {
    case iap1 = "yourApp.purchase1"
    case iap2 = "yourApp.purchase2"
    case subscription1 = "yourApp.subscription1"
    case subscription2 = "yourApp.subscription2"
    
    // ProductRepresentable requires this
    func getId() -> String {
        rawValue
    }
}
```

2. Initialize `PurchaseHelper`, your MainView may look something like this:

```swift
struct MainView: View {
    @StateObject private var purchaseHelper = PurchaseHelper(products: AppProduct.allCases)
    
    var body: some View {
        VStack {
            ...
        }
        .environmentObject(purchaseHelper)
        .onAppear {
            // this will handle fetching purchases and syncing owned purchases
            purchaseHelper.fetchAndSync()
        }
        .onChange(of: purchaseHelper.purchasesReady) { newValue in
            // do something when products are fetched and purchases synced. That's when it's safe to definitively evaluate if user actually has any entitlements
        }
    }
}
```

3. Display and handle product purchases anywhere in the app.

```swift
struct PaywallView: View {
    @EnvironmentObject var purchaseHelper: PurchaseHelper
    
    var body: some View {
        VStack {
            if let product = purchaseHelper.getProduct(AppProduct.subscription1) {
                VStack {
                    // title and price
                    Text(product.displayName)
                    Text(product.displayPrice)
                    // subscribe button
                    Button("Subscribe") {
                        // init purchase flow
                        purchaseHelper.purchase(AppProduct.subscription1)
                    }
                    .disabled(purchaseHelper.loadingInProgress)
                }
            }
        }
        .onChange(of: purchaseHelper.isPurchased(AppProduct.subscription1)) { isPurchased in
            if isPurchased {
                // Success!
            }
        }
    }
}
```

Since `PurchaseHelper` is an `ObservableObject`, any change will automatically propagate to the views utilizing any of the public properties or getters using those properties, as demonstrated in the example above.


## Awaiting results

The calls above are fire-and-forget: they return at once, and one made while `loadingInProgress` is `true` is ignored. When you want to know how something went, use the awaitable calls. Called while another operation is running, they wait for it and then do their work; `loadingInProgress` is `true` while they run.

### Purchase with an outcome

```swift
switch await purchaseHelper.purchaseAndWait(AppProduct.subscription1) {
case .purchased:
    // verified and counted as purchased
case .cancelled:
    // the user closed the purchase sheet
case .pending:
    // Ask to Buy or strong customer authentication; if approved later, it arrives through the transaction listener
case .failed(let failure):
    // .productNotFound, .unverified(error), .error(error) or .unknownResult; failure.error holds the error if there is one
}
```

### Free trial and eligibility

```swift
if let trial = purchaseHelper.getFreeTrialOffer(AppProduct.subscription1),
   await purchaseHelper.isEligibleForIntroOffer(AppProduct.subscription1) == true {
    // show "Start \(trial.period.value)-\(trial.period.unit) free trial"
}
```

Eligibility is per subscription group: a user who has had an introductory offer, or a subscription, of any product in the group is not eligible for the group's introductory offers. `isEligibleForIntroOffer` returns `nil` when the product is not fetched or is not a subscription.

### A plan with or without the free trial

The App Store applies a product's introductory offer to every purchase by an eligible user; the app cannot buy that product without it. To let users choose (a "free trial" switch on the paywall), set up two products per period in the same subscription group, at the same price and level: one with the free trial as its introductory offer and one without any. Buy the trial product only while the switch is on:

```swift
enum AppProduct: String, CaseIterable, ProductRepresentable {
    case yearly = "yourApp.sub.yearly"
    case yearlyTrial = "yourApp.sub.yearly_7D"   // introductory offer: free trial, 1 week

    func getId() -> String { rawValue }
}

// Offer the switch only to users who can have the trial
let trial = purchaseHelper.getFreeTrialOffer(AppProduct.yearlyTrial)
let canHaveTrial = trial != nil && await purchaseHelper.isEligibleForIntroOffer(AppProduct.yearlyTrial) == true

// trialOn: the paywall's switch, shown only when canHaveTrial
let result = await purchaseHelper.purchaseAndWait(trialOn && canHaveTrial ? AppProduct.yearlyTrial : AppProduct.yearly)

// Either product grants the same access
let hasPro = purchaseHelper.isPurchased(AppProduct.yearly) || purchaseHelper.isPurchased(AppProduct.yearlyTrial)
```

Show the plain product's price on the paywall: both products cost the same once the trial ends. The store gives the trial's length as `trial.period` (a value and a unit); a one-week trial comes as 1 week, since App Store Connect offers no 7-day duration.

### Restore purchases

```swift
Button("Restore purchases") {
    Task {
        switch await purchaseHelper.restorePurchases() {
        case .completed(let anyPurchased):
            // anyPurchased: any of the helper's products is owned now
        case .cancelled, .failed:
            // the App Store sync did not finish; the purchases on the device were still synced,
            // so purchaseHelper.isPurchased(...) is up to date
        }
    }
}
```

`restorePurchases()` runs `AppStore.sync()`, which may ask the user to sign in. Use it only behind an explicit button; `syncPurchases()` is enough everywhere else.

### Fetch and sync, awaited

```swift
await purchaseHelper.fetchAndSyncAndWait()          // returns purchasesReady
let fetched = await purchaseHelper.fetchProductsAndWait()
await purchaseHelper.syncPurchasesAndWait()
```

### Changes from outside the app

Transactions made outside the app (another device, an approved Ask to Buy, a refund) arrive through a listener the helper starts on init. A valid one is granted (unless `grantExternalEntitlements` is `false`). For a revoked, expired or upgraded-away one, the helper asks the store's current entitlements whether the product is still owned and removes it only if not, so a subscription in its billing grace period or a late, older renewal keeps it. To hear about it:

```swift
purchaseHelper.onPurchasesChangedExternally = {
    // the purchased products changed; check isPurchased(...) again
}
```


## Options

```swift
PurchaseHelper(
    products: AppProduct.allCases,
    // call Transaction.finish() on verified transactions (default true);
    // leave it on unless you verify transactions on your own backend and finish them there
    autoFinishTransactions: true,
    // mark a product purchased when a verified transaction for it arrives from outside the app,
    // such as another device or an approved Ask to Buy (default true)
    grantExternalEntitlements: true
)
```


## Is That All?

Yes, that’s all you need to get started! There’s no unnecessary boilerplate or overcomplicated abstractions. Everything runs smoothly behind the scenes.

For more advanced configurations and details, check out the public properties and functions in the `PurchaseHelper` class.


## Installation

To integrate it into your project, add it via Swift Package Manager or manually.

### Swift Package Manager
1. In Xcode, select `File > Add Packages`.
2. Enter the URL of the StoreKitHelper repository.
3. Choose the latest version and install.

Or in `Package.swift`:

```swift
.package(url: "https://github.com/mvojtkovszky/StoreKitHelper", from: "0.3.0")
```


## Contributing

Missing something or have suggestions? Feel free to open a PR, and we’ll take a look!
