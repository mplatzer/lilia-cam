// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CameraCore",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [.library(name: "CameraCore", targets: ["CameraCore"])],
    targets: [
        .target(name: "CameraCore", path: "Sources", exclude: ["CameraImportApp.swift", "SonyBluetooth.swift"]),
        .testTarget(name: "CameraCoreTests", dependencies: ["CameraCore"], path: "Tests/CameraCoreTests")
    ]
)
