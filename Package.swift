// swift-tools-version:5.9
import PackageDescription

// Used only by xtool (https://github.com/xtool-org/xtool) to build and install LevelCast
// from Linux/WSL. The Xcode / ios-builder build still comes from project.yml via XcodeGen
// and ignores this file. Same sources (App/), same LoudnessKit dependency, Swift 5 mode.
let package = Package(
    name: "LevelCast",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "LevelCast", targets: ["LevelCast"])
    ],
    dependencies: [
        .package(path: "Packages/LoudnessKit")
    ],
    targets: [
        .target(
            name: "LevelCast",
            dependencies: [.product(name: "LoudnessKit", package: "LoudnessKit")],
            path: "App"
        )
    ]
)
