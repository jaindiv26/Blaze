// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Blaze",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "Blaze",
            targets: ["Blaze"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/kean/Nuke.git", from: "13.2.0"),
        .package(url: "https://github.com/michaeleisel/ZippyJSON.git", from: "1.2.15"),
        .package(url: "https://github.com/link-u/libavif-Xcode.git", exact: "0.9.0-dav1d")
    ],
    targets: [
        .target(
            name: "Blaze",
            dependencies: [
                .product(name: "Nuke", package: "Nuke"),
                .product(name: "ZippyJSON", package: "ZippyJSON"),
                .product(name: "libavif", package: "libavif-Xcode")
            ],
            resources: [
                .process("PrivacyInfo.xcprivacy")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "BlazeTests",
            dependencies: ["Blaze"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
