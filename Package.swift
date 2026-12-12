// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "AcePlay",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "AceCore", targets: ["AceCore"]),
        .library(name: "AceEngineRuntime", targets: ["AceEngineRuntime"]),
        .library(name: "AcePlayer", targets: ["AcePlayer"]),
        .executable(name: "AcePlayApp", targets: ["AcePlayApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/mpvkit/MPVKit.git", exact: "1.1.0-n9.0.2"),
    ],
    targets: [
        .target(
            name: "AceCore",
            dependencies: []
        ),
        .target(
            name: "AceEngineRuntime",
            dependencies: [
                "AceCore",
            ]
        ),
        .target(
            name: "AcePlayer",
            dependencies: [
                "AceCore",
                .product(name: "MPVKit", package: "MPVKit"),
            ]
        ),
        .executableTarget(
            name: "AcePlayApp",
            dependencies: [
                "AceCore",
                "AceEngineRuntime",
                "AcePlayer",
            ]
        ),
        .testTarget(
            name: "AceCoreTests",
            dependencies: [
                "AceCore",
            ]
        ),
        .testTarget(
            name: "AceEngineRuntimeTests",
            dependencies: [
                "AceCore",
                "AceEngineRuntime",
            ]
        ),
        .testTarget(
            name: "AcePlayerTests",
            dependencies: [
                "AceCore",
                "AcePlayer",
            ],
            resources: [
                .copy("Fixtures"),
            ]
        ),
    ]
)
