// swift-tools-version: 6.1

import Foundation
import PackageDescription

// PrismExtensionKit from its published repository, or from a Prism checkout
// while developing against an unreleased protocol:
//   PRISM_KIT_PATH=~/projects/prism/Packages/PrismExtensionKit swift build
let kitPath = Context.environment["PRISM_KIT_PATH"]
let kit: Package.Dependency = kitPath.map { .package(path: $0) }
    ?? .package(url: "https://github.com/prismformac/prism-extension-kit.git", from: "0.18.0")
let kitPackage = kitPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "prism-extension-kit"

let package = Package(
    name: "AgentUsage",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    dependencies: [kit],
    targets: [
        .executableTarget(
            name: "AgentUsage",
            dependencies: [.product(name: "PrismExtensionKit", package: kitPackage)],
            resources: [.process("Localizable.xcstrings")]
        ),
        .testTarget(
            name: "AgentUsageTests",
            dependencies: ["AgentUsage", .product(name: "PrismExtensionTesting", package: kitPackage)]
        ),
    ],
    swiftLanguageModes: [.v6]
)
