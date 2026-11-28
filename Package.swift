// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "swinwin",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "swinwin", targets: ["Swinwin"])],
    targets: [
        .target(name: "SwitcherCore"),
        .executableTarget(name: "Swinwin", dependencies: ["SwitcherCore"]),
        .testTarget(name: "SwitcherCoreTests", dependencies: ["SwitcherCore"]),
    ]
)
