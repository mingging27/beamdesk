// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BeamDesk",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "BeamCore",
            targets: ["BeamCore"]
        ),
        .executable(
            name: "BeamHost",
            targets: ["BeamHost"]
        ),
        .executable(
            name: "BeamRelay",
            targets: ["BeamRelay"]
        )
    ],
    targets: [
        .target(
            name: "BeamCore",
            dependencies: [],
            path: "Sources/BeamCore"
        ),
        .executableTarget(
            name: "BeamHost",
            dependencies: ["BeamCore"],
            path: "Sources/BeamHost"
        ),
        .executableTarget(
            name: "BeamRelay",
            dependencies: ["BeamCore"],
            path: "Sources/BeamRelay"
        ),
        .executableTarget(
            name: "BeamVerify",
            dependencies: ["BeamCore"],
            path: "Sources/BeamVerify"
        ),
        .testTarget(
            name: "BeamCoreTests",
            dependencies: ["BeamCore"],
            path: "Tests/BeamCoreTests"
        )
    ]
)
