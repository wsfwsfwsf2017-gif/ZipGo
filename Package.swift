// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ZipGo",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "ZipGoShared"),
        .target(name: "ZipGoCore", dependencies: ["ZipGoShared"]),
        .executableTarget(name: "ZipGo", dependencies: ["ZipGoShared", "ZipGoCore"]),
        .executableTarget(name: "ZipGoCLI", dependencies: ["ZipGoShared", "ZipGoCore"]),
        .executableTarget(name: "ZipGoChecks", dependencies: ["ZipGoCore", "ZipGoShared"],
                          path: "Tests/ZipGoTests", exclude: ["Fixtures"])
    ],
    swiftLanguageModes: [.v5]
)
