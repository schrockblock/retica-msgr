// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ReTiCAMsgrCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ReTiCAMsgrCore", targets: ["ReTiCAMsgrCore"]),
        // What the Notification Service Extension links: no TCA, no SQLite.
        .library(name: "ReTiCAMsgrPushService", targets: ["ReTiCAMsgrPushService"]),
    ],
    dependencies: [
        .package(path: "../../../pods/ReTiCA"),
        .package(path: "../../../pods/ReTiCAPush"),
        // Meshtastic radio support (spec 2026-10-16 §7 lane E): the app builds the session and the
        // scanner. Same checkout ReTiCA's `../MeshtasticKit` resolves to.
        .package(path: "../../../pods/MeshtasticKit"),
        // MeshCore radio support (spec 2026-11-07 lane D): the app builds the session and the
        // scanner. Same checkout ReTiCA's `../MeshCoreKit` resolves to.
        .package(path: "../../../pods/MeshCoreKit"),
        // RNode radio support (spec 2026-11-08 lane D): the app builds the session and the
        // scanner. Same checkout ReTiCA's `../RNodeKit` resolves to.
        .package(path: "../../../pods/RNodeKit"),
        // The TCA every package in this build compiles: 1.26.2 with upstream PR #3972 applied (the
        // same checkout ReTiCA's `../swift-composable-architecture` resolves to). Stock 1.26.2 keeps
        // the task of every action a running effect has sent, so a receive loop or a timer gets
        // slower and larger with each packet for as long as the app stays up. ReTiCAPush and FCB
        // still name TCA by URL. SwiftPM 6.4 lets a path dependency anywhere in the graph win over
        // a URL of the same identity (with a "Conflicting identity" warning it says will become an
        // error), so ReTiCA's own path dependency would already pick this copy. It is named here,
        // in the root of the app's build, so the choice does not rest on that. Remove it once a
        // TCA release carries the fix.
        .package(path: "../../../pods/swift-composable-architecture"),
        // sharing-grdb was deprecated and replaced by sqlite-data (1.x+).
        // sharing-grdb 0.8.0 (latest) is incompatible with Swift 6.3 due to a
        // ScalarDatabaseFunction.invoke API break in swift-structured-queries 0.22:
        //   - structured-queries <=0.21: old [QueryBinding] API, but Swift 6.3 compat broken
        //   - structured-queries >=0.22: new inout QueryDecoder API, sharing-grdb uses old form
        // sqlite-data 1.x is the official successor that targets structured-queries >=0.34
        // (Swift 6.3 compatible). Product name changed from SharingGRDB to SQLiteData.
        .package(url: "https://github.com/pointfreeco/sqlite-data", from: "1.0.0"),
    ],
    targets: [
        .target(
            name: "ReTiCAMsgrCore",
            dependencies: [
                "ReTiCAMsgrPushService",
                .product(name: "ReTiCANode", package: "ReTiCA"),
                .product(name: "ReTiCAKeychain", package: "ReTiCA"),
                .product(name: "ReTiCAMeshtasticLive", package: "ReTiCA"),
                .product(name: "MeshtasticKit", package: "MeshtasticKit"),
                .product(name: "ReTiCAMeshCoreLive", package: "ReTiCA"),
                .product(name: "MeshCoreKit", package: "MeshCoreKit"),
                .product(name: "ReTiCARNodeLive", package: "ReTiCA"),
                .product(name: "RNodeKit", package: "RNodeKit"),
                .product(name: "ReTiCAPush", package: "ReTiCAPush"),
                .product(name: "ReTiCAPushCore", package: "ReTiCAPush"),
                .product(name: "SQLiteData", package: "sqlite-data"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ],
            resources: [.process("Resources")]
        ),
        .target(
            name: "ReTiCAMsgrPushService",
            dependencies: [
                .product(name: "ReTiCAPushExtension", package: "ReTiCAPush"),
                // The own ratchet ring's read-only Keychain read. ReTiCAPushExtension already links
                // this module, so the extension links nothing new.
                .product(name: "ReTiCAKeychain", package: "ReTiCA"),
            ]
        ),
        .testTarget(
            name: "ReTiCAMsgrCoreTests",
            dependencies: [
                "ReTiCAMsgrCore",
                .product(name: "ReTiCAInterfaces", package: "ReTiCA"),
                .product(name: "ReTiCATransport", package: "ReTiCA"),
                .product(name: "ReTiCAKeychain", package: "ReTiCA"),
                .product(name: "ReTiCAPush", package: "ReTiCAPush"),
                .product(name: "ReTiCAPushCore", package: "ReTiCAPush"),
                .product(name: "MeshtasticKit", package: "MeshtasticKit"),
                .product(name: "ReTiCAMeshCoreLive", package: "ReTiCA"),
                .product(name: "MeshCoreKit", package: "MeshCoreKit"),
                .product(name: "ReTiCARNodeLive", package: "ReTiCA"),
                .product(name: "RNodeKit", package: "RNodeKit"),
            ]
        ),
    ]
)
