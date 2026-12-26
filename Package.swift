// swift-tools-version: 5.7
import PackageDescription

let package = Package(
    name: "streamkit-ios",
    platforms: [.iOS(.v15)],
    products: [.library(name: "PubfuseStreamKit", targets: ["PubfuseStreamKit"])],
    dependencies: [
        .package(url: "https://github.com/webrtc-sdk/Specs.git", exact: "114.5735.8"),
    ],
    targets: [
        .target(name: "PubfuseStreamKit", dependencies: [.product(name: "WebRTC", package: "Specs")]),
    ]
)
