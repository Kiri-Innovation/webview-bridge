# SDK Implementation Guide

**Status:** Initial SDKs, not yet verified in real WebViews. The [public API](api.md) defines application behavior; the [v1 protocol](protocol.md) defines messages and error codes.

## SDK and Transport Responsibilities

- **`RawBridge` (internal):** Bind to the WebView, send and receive complete JSON messages, and report document closure. If the host opts in to `trustedOrigin`, the native binding checks origin before forwarding messages from the page. Never deliver a reply to a later document.
- **`Bridge`:** Own JSON encoding and decoding, handler and listener registries, and pending calls. Await each handler without blocking reception of other messages. Remove pending entries on completion, failure, or closure.
- **`TypedBridge` (optional):** Convert between JSON values and application models using a platform codec such as Swift `Codable`. Reuse the default bridge's registrations and request state. This layer is not required for the first integration or for Web and HarmonyOS.

| Platform | Async convention and decoded values |
| --- | --- |
| Web | `Promise` / `await` with JS values. |
| iOS | `try await` with Foundation values from `JSONSerialization`. |
| Android | Kotlin `suspend` for messaging; choose `org.json` or an existing library's JSON tree in the host. |
| HarmonyOS | `Promise` / `await`; verify the value representation on the target ArkTS SDK. |

Each platform README documents its verified setup, signatures, lifecycle hooks, supported versions, and usage examples.

## Initialization and Lifecycle

### Required startup order

Initialize once per supported document, in the native binding and the Web entry point. Do not wait for UI rendering, business data, or the first user action. Registration is optional; register anything needed at readiness before starting the handshake. The binding helpers below are pseudocode, not SDK APIs.

#### Native startup

Install the receive endpoint and start initialization **before navigation**. `initialize()` arms the endpoint before returning its awaitable result. The host then loads the page and only then waits for readiness; waiting first would prevent Web from joining the handshake.

```text
bridge = bindNativeBridge(webView)
bridge.register('settings.get', readSettings)
ready = bridge.initialize()
webView.load(url)
await ready
```

#### Web startup

Install the receiver in the page's startup code. `initialize()` sends the `bridge.ready` control message; it does not use application `emit`. Await the handshake and handle failure even if features use `onReady` separately.

```js
async function startWebBridge() {
  const bridge = bindWebBridge()
  bridge.register('ui.getTheme', readThemeSnapshot)
  try {
    await bridge.initialize()
  } catch (error) {
    disableBridgeFeatures(error)
    return
  }
  enableBridgeFeatures(bridge)
}
```

### Handshake and document closure

- **Confirmation order:** Native verifies the document and enables inbound dispatch before confirming v1. Web can call as soon as it processes the confirmation. Native's first application message must arrive after that confirmation.
- **Initialization failure:** Fatal transport failure rejects initialization and closes the instance without retrying. The bridge does not impose an internal handshake timer; close the bridge on page load failure or teardown (or apply a caller-side deadline) if the peer never connects.
- **Session ownership:** Tie the session to a document, not a URL or view. A same-document route change can unregister component handlers without restarting the handshake. Document replacement, reload, page-load failure, or WebView teardown rejects pending initialization and calls on the surviving endpoint. Use a fresh bridge for the next document and ignore old replies.

## First Implementation

Start with Web and one native platform. Verify readiness on both endpoints, the first call triggered by each readiness notification, a send before readiness, and a document closing during initialization. Verify calls in both directions, out-of-order responses, unknown or late replies, and a same-URL reload with a pending call.

The initial adapters use `WKScriptMessageHandler` and `callAsyncJavaScript` (bound to the frame that sent `ready`) on iOS, `WebViewCompat.addWebMessageListener` on Android, and an ArkWeb message port on HarmonyOS (whose `postMessage` natively targets the top-level document). Hosts own navigation and page-path policies and may optionally pass `trustedOrigin` when restricting a multi-origin WebView. Also verify a fresh consumer checkout with the pinned submodule and local SDK dependencies.
