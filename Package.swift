// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "BMx280",
    platforms: [.iOS(.v26), .macOS(.v26)],  // ignored on Linux but editing with Xcode requires it
    products: [
        .library(name: "BME280", targets: ["BME280"]),
        .library(name: "BMP280", targets: ["BMP280"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-collections.git", from: "1.3.0"),
        .package(url: "https://github.com/apple/swift-log", from: "1.6.0"),
        .package(url: "https://github.com/nallick/i2c.git", from: "1.2.0"),
    ],
    targets: [
        .target(
            name: "BME280",
            dependencies: [
                .product(name: "Collections", package: "swift-collections"),
                .product(name: "i2c", package: "i2c"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .target(
            name: "BMP280",
            dependencies: [
                .product(name: "Collections", package: "swift-collections"),
                .product(name: "i2c", package: "i2c"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
    ]
)
