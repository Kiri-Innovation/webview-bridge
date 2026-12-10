import WebKit
import XCTest
import WebViewBridge

private final class FixtureScheme: NSObject, WKURLSchemeHandler {
    let url = URL(string: "bridge-test://app/index.html")!
    let html: Data

    init(html: Data) { self.html = html }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard task.request.url == url else {
            task.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: html.count, textEncodingName: "utf-8"))
        task.didReceive(html)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

final class WebViewSmokeTests: XCTestCase {
    @MainActor
    func testBidirectionalCallsAndSameURLReload() async throws {
        let fixture = FixtureScheme(html: try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "page", withExtension: "html"))))
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(fixture, forURLScheme: fixture.url.scheme!)
        let webView = WKWebView(frame: .zero, configuration: config)
        let first = try await checkDocument(in: webView, url: fixture.url)
        let second = try await checkDocument(in: webView, url: fixture.url)
        XCTAssertNotEqual(first, second)
    }

    @MainActor
    private func checkDocument(in webView: WKWebView, url: URL) async throws -> String {
        let bridge = WebViewBridge(webView: webView)
        defer { bridge.close() }
        _ = try bridge.register("native.echo") { $0 }
        let checked = expectation(description: "Web verified its native call")
        var id: String?
        _ = try bridge.on("page.checked") { value in
            id = value as? String
            checked.fulfill()
        }

        let ready = bridge.initialize()
        webView.load(URLRequest(url: url))
        try await ready.value
        let params: NSDictionary = ["echo": ["桥", NSNull(), 42, true]]
        let result = try await bridge.call("page.echo", params: params)
        XCTAssertEqual(result as? NSDictionary, params)
        await fulfillment(of: [checked], timeout: 5)
        return try XCTUnwrap(id)
    }
}
