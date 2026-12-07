// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RigBar",
    platforms: [.macOS(.v14)],
    targets: [
        // Pure logic plus the read-only system probe: what runs, who started it, how big it is.
        // Never signals, starts or stops anything.
        .target(
            name: "RigCore",
            path: "Sources/RigCore"
        ),
        // Menu bar app (LSUIElement), watch-only in step 1.
        .executableTarget(
            name: "RigBar",
            dependencies: ["RigCore"],
            path: "Sources/RigBar",
            exclude: ["Info.plist"]
        ),
        // Terminal tool: the same snapshot as text or JSON.
        .executableTarget(
            name: "rig-snapshot",
            dependencies: ["RigCore"],
            path: "Sources/RigSnapshot"
        ),
        .testTarget(
            name: "RigCoreTests",
            dependencies: ["RigCore"],
            path: "Tests/RigCoreTests"
        ),
    ]
)
