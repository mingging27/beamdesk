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
        .library(
            name: "BeamMedia",
            targets: ["BeamMedia"]
        ),
        .library(
            name: "BeamHostKit",
            targets: ["BeamHostKit"]
        ),
        .executable(
            name: "BeamHost",
            targets: ["BeamHost"]
        ),
        .executable(
            name: "BeamSelfCheck",
            targets: ["BeamSelfCheck"]
        ),
        .executable(
            name: "BeamInputProbe",
            targets: ["BeamInputProbe"]
        )
    ],
    targets: [
        .target(
            name: "BeamCore",
            dependencies: [],
            path: "Sources/BeamCore"
        ),
        .target(
            name: "BeamMedia",
            dependencies: ["BeamCore"],
            path: "Sources/BeamMedia"
        ),
        .target(
            name: "BeamHostKit",
            dependencies: ["BeamCore", "BeamMedia"],
            path: "Sources/BeamHostKit"
        ),
        .executableTarget(
            name: "BeamHost",
            dependencies: ["BeamCore", "BeamMedia", "BeamHostKit"],
            path: "Sources/BeamHost"
        ),
        .executableTarget(
            name: "BeamSelfCheck",
            dependencies: ["BeamCore", "BeamMedia", "BeamHostKit"],
            path: "Sources/BeamSelfCheck"
        ),
        .executableTarget(
            name: "BeamInputProbe",
            dependencies: [],
            path: "Sources/BeamInputProbe"
        ),
        .testTarget(
            name: "BeamCoreTests",
            dependencies: ["BeamCore", "BeamMedia", "BeamHostKit"],
            path: "Tests/BeamCoreTests"
        )
    ]
)
