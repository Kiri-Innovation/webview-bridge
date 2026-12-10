// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WebViewBridge",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "WebViewBridge", targets: ["WebViewBridge"])],
    targets: [
        .target(
            name: "WebViewBridge",
            path: "ios/Sources/WebViewBridge"
        ),
        .testTarget(
            name: "WebViewBridgeTests",
            dependencies: ["WebViewBridge"],
            path: "ios/Tests/WebViewBridgeTests"
        )
    ]
)
