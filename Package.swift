// swift-tools-version: 6.3

import PackageDescription

let package = Package(
    name: "RNodeKit",
    platforms: [.iOS(.v17), .macOS(.v13), .macCatalyst(.v17)],
    products: [
        .library(name: "RNodeKit", targets: ["RNodeKit"]),
        .library(name: "RNodeMock", targets: ["RNodeMock"]),
    ],
    dependencies: [
        .package(url: "https://github.com/schrockblock/fcb.git", branch: "main"),
        .package(url: "https://github.com/NordicSemiconductor/IOS-CoreBluetooth-Mock.git", from: "1.0.0"),
        // Test-only (TestClock, LockIsolated). Already in the graph via FCB.
        .package(url: "https://github.com/pointfreeco/swift-composable-architecture", from: "1.0.0"),
    ],
    targets: [
        .target(
            name: "RNodeKit",
            dependencies: [
                .product(name: "FCBComposable", package: "FCB"),
            ]
        ),
        .target(
            name: "RNodeMock",
            dependencies: [
                "RNodeKit",
                .product(name: "CoreBluetoothMock", package: "IOS-CoreBluetooth-Mock"),
            ]
        ),
        .testTarget(
            name: "RNodeKitTests",
            dependencies: [
                "RNodeKit",
                "RNodeMock",
                .product(name: "FCBComposable", package: "FCB"),
                .product(name: "CoreBluetoothMock", package: "IOS-CoreBluetooth-Mock"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ],
            exclude: ["Fixtures"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
