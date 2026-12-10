// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WebViewSmoke",
    platforms: [.iOS(.v15), .macOS(.v12)],
    dependencies: [.package(name: "WebViewBridge", path: "../../..")],
    targets: [
        .testTarget(name: "WebViewSmokeTests", dependencies: [.product(name: "WebViewBridge", package: "WebViewBridge")],
                    resources: [.copy("page.html")])
    ]
)
