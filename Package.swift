// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Sesame",
    platforms: [.macOS(.v13)],
    products: [.library(name: "Sesame", targets: ["Sesame"])],
    targets: [
        // No dependencies: CryptoKit (Ed25519), IOKit (fingerprint), Security (Keychain).
        .target(name: "Sesame"),
        .testTarget(name: "SesameTests", dependencies: ["Sesame"]),
    ]
)
