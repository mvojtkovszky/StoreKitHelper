// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StoreKitHelper",
    platforms: [
        .iOS(.v16),
        // for `swift test` on the Mac; `any Collection<ProductRepresentable>` needs the macOS 13 runtime
        .macOS(.v13)
    ],
    products: [
        .library(name: "StoreKitHelper", targets: ["StoreKitHelper"]),
    ],
    dependencies: [

    ],
    targets: [
        .target(name: "StoreKitHelper", dependencies: []),
        .testTarget(name: "StoreKitHelperTests", dependencies: ["StoreKitHelper"])
    ]
)
