# HarmonyOS SDK

Register the submodule's `harmonyos/` HAR module in your project-level `build-profile.json5` and add an OHPM `file:` dependency in the consuming module's `oh-package.json5`:

```json5
// build-profile.json5 (project root)
"modules": [
  { "name": "webview_bridge", "srcPath": "./vendor/webview-bridge/harmonyos" }
]
```

```json5
// entry/oh-package.json5
"dependencies": {
  "webview_bridge": "file:../vendor/webview-bridge/harmonyos"
}
```

The adapter targets the ArkWeb and ArkTS APIs available at API 21. The HAR builds with the API 26 SDK. The minimum supported runtime still needs verification.

Create one bridge with a `WebviewController` (and optional `WebViewBridgeOptions`). Before mounting the Web component, register any startup handlers and call `initialize()`. Install the bootstrap script before navigation and offer the port once the page has loaded:

```ts
const bridge = new WebViewBridge(controller, {
  onDiagnostic: (event) => {
    console.info('[WebViewBridge]', event.kind, event.code ?? '', event.reason ?? '');
  },
});
const unregister = bridge.register('settings.get', readSettings);
const unclose = bridge.onClose((error) => {
  console.info('[WebViewBridge] closed:', error.code);
});
const ready = bridge.initialize();
```

```ts
Web({ src: pageUrl, controller: controller })
  .javaScriptOnDocumentStart([bridge.bootstrapScript()])
  .onPageEnd(() => bridge.offerPort())
```

Handle the initialization promise separately from mounting the Web view:

```ts
await ready;
const theme = await bridge.call('ui.getTheme', null);
await bridge.emit('settings.changed', currentSettings);
```

Calls and events receive decoded ArkTS values (`Object | null`); validate the application shape. `bootstrapScript()` returns ArkWeb's native `ScriptItem` type directly so it can be assigned to `ScriptItem[]` without wrapping. `register`, `on`, `onReady`, and `onClose` return cleanup functions. `BridgeError` exposes `code` and `message`; invalid local arguments fail with `INVALID_ARGUMENT`. When `options.onDiagnostic` is omitted, high-signal failures and drops (`handshake_failed`, `message_dropped`, `port_offer_skipped`, `handler_failed`, `listener_failed`) emit a metadata-only warning via `hilog.warn`.

> **Web startup note:** Because `offerPort()` runs in `onPageEnd` (`window.load`), the Web page must not block document loading with a top-level `await bridge.initialize()`. Start initialization asynchronously and use `bridge.onReady(...)` for one-shot lifecycle events.

By default, the bridge does not restrict page paths or origins (`scriptRules: ['*']`, `postMessage(..., '*')`). Note that ArkWeb's `controller.postMessage` natively delivers the message port to the top-level document only. Hosts own navigation policy and may optionally pass `options.trustedOrigin` (for example `'https://example.com'`) when restricting a multi-origin WebView.

Close the old bridge before document replacement, reload, main-document load failure, or teardown. Keep the same session for route changes inside one document; components only dispose their registrations and subscriptions.

See the [device test guide](../tests/README.md#harmonyos-device-tests) for the contract suite and the [real ArkWeb smoke test](../tests/README.md#harmonyos-arkweb-with-an-intercepted-https-page) for the port handshake, calls, and a same-URL reload.
