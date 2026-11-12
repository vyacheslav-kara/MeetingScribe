// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "MeetingScribe",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "MeetingScribe",
            path: "Sources/MeetingScribe"
        )
    ]
)
