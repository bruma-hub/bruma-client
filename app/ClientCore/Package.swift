// swift-tools-version: 6.2
// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later
import PackageDescription

let package = Package(
    name: "ClientCore",
    platforms: [.macOS(.v26)],
    products: [.library(name: "ClientCore", targets: ["ClientCore"])],
    targets: [
        .target(name: "ClientCore"),
        .testTarget(name: "ClientCoreTests", dependencies: ["ClientCore"]),
    ],
    swiftLanguageModes: [.v6]
)
