// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Smaccer",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "Smaccer",
            path: "Sources/Smaccer"
        )
    ]
)
