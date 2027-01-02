// swift-tools-version: 6.1
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "NextcloudFileProviderKit",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "NextcloudFileProviderKit",
            targets: ["NextcloudFileProviderKit"]
        ),
        .library(
            name: "NextcloudFileProviderXPC",
            targets: ["NextcloudFileProviderXPC"]
        ),
        .library(
            name: "NextcloudShareWire",
            targets: ["NextcloudShareWire"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/nextcloud/NextcloudCapabilitiesKit.git", from: "2.6.0"),
        .package(url: "https://github.com/bruma-hub/NextcloudKit", revision: "bc253831548004f5a9e224bded8e3cf700cd927b"),
        .package(url: "https://github.com/nicklockwood/SwiftFormat", from: "0.55.0"),
        .package(url: "https://github.com/realm/realm-swift.git", from: "20.0.5"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.11.0")
    ],
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .target(
            name: "NextcloudFileProviderXPC",
            path: "Sources/NextcloudFileProviderXPC",
            publicHeadersPath: "include"
        ),
        // Without dependencies, so that a process which only shows the Share sheet links neither the engine nor its database.
        .target(
            name: "NextcloudShareWire"
        ),
        .target(
            name: "NextcloudFileProviderKit",
            dependencies: [
                "NextcloudFileProviderXPC",
                "NextcloudShareWire",
                .product(name: "NextcloudCapabilitiesKit", package: "NextcloudCapabilitiesKit"),
                .product(name: "NextcloudKit", package: "NextcloudKit"),
                .product(name: "RealmSwift", package: "realm-swift"),
                .product(name: "GRDB", package: "GRDB.swift")
            ],
            resources: [
                .process("Resources")
            ]
        ),
        .target(
            name: "NextcloudFileProviderKitMocks",
            dependencies: [
                "NextcloudFileProviderKit"
            ]
        ),
        .target(
            name: "TestInterface",
            dependencies: [
                "NextcloudFileProviderKit",
                "NextcloudFileProviderKitMocks"
            ],
            path: "Tests/Interface"
        ),
        .testTarget(
            name: "TestInterfaceTests",
            dependencies: ["NextcloudFileProviderKit", "TestInterface"],
            path: "Tests/InterfaceTests"
        ),
        .testTarget(
            name: "NextcloudFileProviderKitTests",
            dependencies: ["NextcloudFileProviderKit", "NextcloudShareWire", "TestInterface"]
        )
    ]
)
