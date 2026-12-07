// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "MinuteFlow",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "MinuteFlow", targets: ["MinuteFlow"])
    ],
    targets: [
        .executableTarget(
            name: "MinuteFlow",
            path: "MinuteFlow",
            exclude: ["Supporting"],
            resources: [
                .copy("Resources/AppIcon.icns")
            ],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Security"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .testTarget(
            name: "MinuteFlowV2Tests",
            dependencies: ["MinuteFlow"],
            path: "MinuteFlowV2Tests",
            swiftSettings: [
                .unsafeFlags([
                    "-plugin-path",
                    "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
                ])
            ]
        )
    ]
)
