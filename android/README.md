# Android SDK

Add the submodule's `android/` directory as a Gradle included build:

```kotlin
includeBuild("vendor/webview-bridge/android")
```

Depend on `com.kiri:webview-bridge:0.1.0`. The module uses Android Gradle Plugin 9.5.3, compile SDK 36, and min SDK 24. A supported WebView provider with `WEB_MESSAGE_LISTENER` is required.

> **Note:** Gradle included builds do not inherit the host project's `local.properties`. Ensure `ANDROID_HOME` (or `ANDROID_SDK_ROOT`) is set in the environment, or place a gitignored `local.properties` inside `vendor/webview-bridge/android/`.

Set up on the main thread before loading or restoring the page:

```kotlin
val bridge = WebViewBridge(
    webView,
    WebViewBridgeOptions(
        onDiagnostic = { event -> Log.d("WebViewBridge", event.toString()) },
    ),
)
val unregister = bridge.register("settings.get") {
    buildJsonObject { put("theme", "dark") }
}
val unclose = bridge.onClose { error -> Log.d("WebViewBridge", "closed: ${error.code}") }
val ready = bridge.initialize()
webView.loadUrl(pageUrl)
ready.await()

val theme = bridge.call("ui.getTheme", JsonNull)
bridge.emit("settings.changed", buildJsonObject { put("theme", "dark") })
```

Calls and sends are suspend functions on the main dispatcher. Parameters, results, and event data use `kotlinx.serialization.json.JsonElement`; no model serializer is required. `register`, `on`, `onReady`, and `onClose` return cleanup functions. `BridgeError` exposes `code` and the exception message; invalid local arguments fail with `INVALID_ARGUMENT`. Canceling a caller's `Deferred` from `initialize()` or coroutine calling `call()` stops only that caller's wait without closing the bridge or aborting a shared handshake.

### Typed `kotlinx.serialization` Extensions

Optional `inline reified` extensions are provided in `WebViewBridgeTyped.kt` (defaulting to `DefaultBridgeJson` with `ignoreUnknownKeys = true` and `encodeDefaults = true`, or passing a custom `Json`):

```kotlin
val profile: UserProfile = bridge.call("user.getProfile")
val item: Item? = bridge.call("items.find", query)
bridge.call<OpenParams, Unit>("doc.open", OpenParams(url))
bridge.emit("settings.changed", Settings(theme = "dark"))
val unsub = bridge.on<ThemeState>("ui.themeChanged") { state -> /* ... */ }
val unreg = bridge.register<OpenParams, Unit>("doc.open") { params -> openDocument(params) }
```

Codec failures map cleanly to protocol errors: encoding fails with `ENCODE_ERROR`, `call` response decoding fails with `INVALID_RESPONSE`, `register` parameter decoding responds with `INVALID_PARAMS`, and `on` payload decode mismatches drop the event and emit `LISTENER_FAILED` (`reason = "decode_failed"`). When `options.onDiagnostic` is `null`, high-signal failures and drops (`HANDSHAKE_FAILED`, `MESSAGE_DROPPED`, `HANDLER_FAILED`, `LISTENER_FAILED`) emit a metadata-only warning via `Log.w("WebViewBridge", ...)`.

Call `initialize()` before any document can run JavaScript, including WebView state restoration. Close the old instance on replacement, reload, load failure, renderer exit, or teardown. By default, the bridge does not restrict page paths, origins, or subframes (`allowedOriginRules = setOf("*")`), and scopes replies to the `JavaScriptReplyProxy` that completed the `ready` handshake. Hosts own navigation policy and may optionally pass `WebViewBridgeOptions(trustedOrigin = "https://appassets.androidplatform.net")` when restricting a multi-origin WebView. Providers without `WEB_MESSAGE_LISTENER` fail with `BRIDGE_UNAVAILABLE`; there is no fallback to `addJavascriptInterface`.
