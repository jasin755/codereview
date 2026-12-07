// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CodeReview",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "CodeReview",
            path: "Sources/CodeReview",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CodeReviewTests",
            dependencies: ["CodeReview"],
            path: "Tests/CodeReviewTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
