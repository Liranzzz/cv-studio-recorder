// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "CVStudioRecorder",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "CVStudioRecorder", path: "Sources/CVStudioRecorder")
    ]
)
