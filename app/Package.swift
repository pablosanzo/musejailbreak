// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MuseJailbreak",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .executable(name: "MuseJailbreak", targets: ["MuseJailbreak"]),
    ],
    targets: [
        .executableTarget(
            name: "MuseJailbreak",
            path: "Sources/MuseJailbreak",
            resources: [
                .process("Resources"),
            ]
        ),
    ]
)
