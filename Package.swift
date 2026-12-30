// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MacFS",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MacFSCore", targets: ["MacFSCore"]),
        .executable(name: "macfs-helper", targets: ["macfs-helper"]),
        .executable(name: "MacFS", targets: ["MacFSApp"]),
    ],
    targets: [
        .target(
            name: "MacFSCore",
            path: "Sources/MacFSCore"
        ),
        .executableTarget(
            name: "macfs-helper",
            dependencies: ["MacFSCore"],
            path: "Sources/macfs-helper"
        ),
        .executableTarget(
            name: "MacFSApp",
            dependencies: ["MacFSCore"],
            path: "Sources/MacFSApp",
            linkerSettings: [
                .linkedFramework("DiskArbitration"),
                .linkedFramework("AppKit"),
            ]
        ),
        .testTarget(
            name: "MacFSCoreTests",
            dependencies: ["MacFSCore"],
            path: "Tests/MacFSCoreTests"
        ),
    ]
)
