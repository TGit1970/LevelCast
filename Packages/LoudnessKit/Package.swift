// swift-tools-version:5.9
import PackageDescription

// LoudnessKit is deliberately free of AVFoundation / UIKit. It only depends on
// Foundation, so its tests run with `swift test` on macOS (no simulator) and
// the DSP can be exercised with synthetic signals.
let package = Package(
    name: "LoudnessKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "LoudnessKit", targets: ["LoudnessKit"])
    ],
    targets: [
        .target(name: "LoudnessKit"),
        .testTarget(name: "LoudnessKitTests", dependencies: ["LoudnessKit"])
    ]
)
