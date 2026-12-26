// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ShotGridDashboard",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "ShotGridDashboard", path: "Sources/ShotGridDashboard")
    ]
)
