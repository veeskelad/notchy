// swift-tools-version:5.9
import PackageDescription

// Notchy.app is assembled from these executables by scripts/build-app.sh (Info.plist, signing).
let package = Package(
    name: "Notchy",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "Notchy", dependencies: ["FanKit"], path: "Sources/Notchy"),
        // The root helper that sets fan speed (installed on request, see scripts/fan-helper.sh).
        .executableTarget(name: "NotchyFanHelper", dependencies: ["FanKit"], path: "Sources/NotchyFanHelper"),
        .target(name: "FanKit", path: "Sources/FanKit"),
        .testTarget(name: "FanKitTests", dependencies: ["FanKit"], path: "tests/FanKitTests"),
    ]
)
