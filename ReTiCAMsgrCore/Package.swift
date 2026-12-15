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
        // None of these has a tagged release yet, so each follows its repository's main branch. To
        // build against a local checkout of one (an unlanded ReTiCA branch, say), swap its line for
        // `.package(path: "../../../pods/<Name>")`: a root path dependency takes the place of every
        // URL one with the same identity in the graph.
        .package(url: "https://github.com/schrockblock/retica.git", branch: "main"),
        // Identity `retica-push`, from the repository name: a local checkout replaces it only from a
        // directory named `retica-push` (see the README's "Dependencies").
        .package(url: "https://github.com/schrockblock/retica-push.git", branch: "main"),
        // Meshtastic radio support (spec 2026-10-16 §7 lane E): the app builds the session and the
        // scanner. The same package ReTiCA names.
        .package(url: "https://github.com/schrockblock/meshtastickit.git", branch: "main"),
        // MeshCore radio support (spec 2026-11-07 lane D): the app builds the session and the
        // scanner. The same package ReTiCA names.
        .package(url: "https://github.com/schrockblock/meshcorekit.git", branch: "main"),
        // RNode radio support (spec 2026-11-08 lane D): the app builds the session and the
        // scanner. The same package ReTiCA names.
        .package(url: "https://github.com/schrockblock/rnodekit.git", branch: "main"),
        // The TCA every package in this build compiles: the branch of upstream PR #3972, the same
        // one ReTiCA and ReTiCAPush name. Stock 1.26.2 keeps the task of every action a running
        // effect has sent, so a receive loop or a timer gets slower and larger with each packet for
        // as long as the app stays up. FCB and the radio kits still name the pointfreeco URL, so it
        // is named here, in the root of the app's build, where the choice is explicit. Go back to
        // the pointfreeco URL once a TCA release carries the fix.
        .package(url: "https://github.com/Reflow-AI/swift-composable-architecture", branch: "release-finished-effect-tasks"),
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
                .product(name: "ReTiCAPush", package: "retica-push"),
                .product(name: "ReTiCAPushCore", package: "retica-push"),
                .product(name: "SQLiteData", package: "sqlite-data"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ],
            resources: [.process("Resources")]
        ),
        .target(
            name: "ReTiCAMsgrPushService",
            dependencies: [
                .product(name: "ReTiCAPushExtension", package: "retica-push"),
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
                .product(name: "ReTiCAPush", package: "retica-push"),
                .product(name: "ReTiCAPushCore", package: "retica-push"),
                .product(name: "MeshtasticKit", package: "MeshtasticKit"),
                .product(name: "ReTiCAMeshCoreLive", package: "ReTiCA"),
                .product(name: "MeshCoreKit", package: "MeshCoreKit"),
                .product(name: "ReTiCARNodeLive", package: "ReTiCA"),
                .product(name: "RNodeKit", package: "RNodeKit"),
            ]
        ),
    ]
)
