// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SmartMaintenance",
    platforms: [.iOS(.v14), .macOS(.v11)],
    products: [
        .library(name: "SmartMaintenance", targets: ["SmartMaintenance"]),
    ],
    dependencies: [
        // Only used on Linux (servers and CI); Apple platforms use CryptoKit and the system SQLite
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0"),
    ],
    targets: [
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite", providers: [.apt(["libsqlite3-dev"])]),
        .target(
            name: "SmartMaintenance",
            dependencies: [
                .target(name: "CSQLite", condition: .when(platforms: [.linux])),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ]
        ),
        .testTarget(name: "SmartMaintenanceTests", dependencies: ["SmartMaintenance"]),
    ]
)
