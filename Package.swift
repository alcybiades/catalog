// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Catalog",
    // Liquid Glass and the Wikipedia reader's SwiftUI need macOS 26. The iOS
    // companion app (iOS/, see docs/ios.md) uses CatalogCore on iOS 26.
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .executable(name: "Catalog", targets: ["Catalog"]),
        .library(name: "CatalogCore", targets: ["CatalogCore"]),
    ],
    targets: [
        .executableTarget(
            name: "Catalog",
            path: "Sources/Catalog",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // UI-free code shared with the iOS app. The Mac target doesn't use it
        // yet: `Sources/CatalogCore/Mirrored` holds verbatim copies of Mac
        // files (checked by `make core-drift`); see docs/ios.md.
        .target(
            name: "CatalogCore",
            path: "Sources/CatalogCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
