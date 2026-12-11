// swift-tools-version:5.8
import PackageDescription

let package = Package(
    name: "RunnerCore",
    platforms: [
        .iOS(.v15),
        .macOS(.v11),
    ],
    products: [
        .library(name: "RunnerCore", targets: ["RunnerCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/jedisct1/swift-sodium.git", from: "0.12.0"),
    ],
    targets: [
        .target(
            name: "RunnerCore",
            dependencies: [
                .product(name: "Clibsodium", package: "swift-sodium"),
            ]
        ),
        .testTarget(
            name: "RunnerCoreTests",
            dependencies: ["RunnerCore"],
            resources: [.process("Resources")]
        ),
    ]
)
