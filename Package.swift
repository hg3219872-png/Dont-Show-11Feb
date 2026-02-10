// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ScreenRedactorPro",
    platforms: [
        .macOS(.v12)
    ],
    products: [
        .executable(
            name: "ScreenRedactorPro",
            targets: ["ScreenRedactorPro"]
        )
    ],
    dependencies: [],
    targets: [
        .executableTarget(
            name: "ScreenRedactorPro",
            dependencies: [],
            path: "Sources/ScreenRedactorPro"
        )
    ]
)
