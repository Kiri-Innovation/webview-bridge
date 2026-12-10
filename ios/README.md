# iOS SDK

Add this repository (`https://github.com/Kiri-Innovation/webview-bridge.git`) as a Swift package pinned to a tag or commit (or add the repository root as a local Swift package). The product is `WebViewBridge`, with an iOS 15 deployment target. For generated Xcode projects, add the dependency to the project generation configuration rather than editing the generated project.

Set up on the main actor:

```swift
import WebKit
import WebViewBridge

let bridge = WebViewBridge(webView: webView, options: .init(
    onDiagnostic: { print("[bridge]", $0) }
))
let unregister = try bridge.register("settings.get") { _ in ["theme": "dark"] }
let unclose = bridge.onClose { error in print("closed:", error.code) }
let readiness = bridge.initialize()
webView.load(URLRequest(url: pageURL))
try await readiness.value

let theme = try await bridge.call("ui.getTheme", params: NSNull())
try await bridge.emit("settings.changed", data: ["theme": "dark"])
```

`register`, `on`, `onReady`, and `onClose` are local registrations with cleanup functions. `isReady()` checks current readiness. Calls, handler input and output, and events use decoded Foundation JSON values, including `NSNull`. `BridgeError` exposes `code` and `message`; invalid local arguments fail with `INVALID_ARGUMENT`. Canceling a caller's `Task` waiting on `initialize()` or `call(...)` stops only that caller's wait without closing the bridge.

### Typed `Codable` Extensions

Optional `Codable` overloads are provided in `WebViewBridge+Codable.swift` (all accept optional custom `JSONEncoder` / `JSONDecoder`):

```swift
let profile = try await bridge.call("user.getProfile", as: UserProfile.self)
let item = try await bridge.call("items.find", params: query, as: Item?.self)
try await bridge.call("ui.setTheme", params: theme, as: Void.self)
try await bridge.emit("settings.changed", data: Settings(theme: "dark"))
let unsub = try bridge.on("ui.themeChanged", as: ThemeState.self) { state in
    // decoded ThemeState on @MainActor
}
let unreg = try bridge.register("doc.open", params: OpenParams.self) { params in
    try await openDocument(params)
}
```

Codec failures map cleanly to protocol errors: encoding fails with `ENCODE_ERROR`, `call` response decoding fails with `INVALID_RESPONSE`, `register` parameter decoding responds with `INVALID_PARAMS`, and `on` payload decode mismatches drop the event and report `listener_failed` (`reason: "decode_failed"`). When `options.onDiagnostic` is `nil`, high-signal failures and drops (`handshake_failed`, `message_dropped`, `handler_failed`, `listener_failed`) emit a metadata-only warning via `os.Logger`.

Bind a fresh instance before each document load and call `initialize()` before calling `webView.load(...)`. The host should close the old bridge when replacing or reloading the document, on load failure, on content-process termination, or on teardown. Internally, `WebViewBridge` registers a weak proxy for `webViewBridgeV1` so the content controller does not create a retain cycle.

By default, the bridge does not restrict page paths, origins, or subframes: replies are routed via `callAsyncJavaScript` to the `WKFrameInfo` that completed the `ready` handshake. Hosts own navigation policy and may optionally pass `options.trustedOrigin` (for example `"https://example.com"` or `"myapp://app.local"`) when restricting a multi-origin WebView. The [WebView smoke test](../tests/README.md#apple-wkwebview-and-a-custom-url-scheme) covers a custom-scheme page and same-URL reload in WKWebView.
