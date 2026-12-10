# Cross-Platform API Design

**Status:** Design draft. These rules apply to Web, iOS, Android, and HarmonyOS. The examples use JavaScript-style pseudocode, not platform-specific signatures. Each SDK documents its concrete API in its own README.

A `Bridge` is one endpoint of a WebView document session. Both endpoints can call, handle requests, and send events. See the [protocol](protocol.md) for messages and the [implementation guide](implementation.md) for startup.

## Calls and Events

```text
call(method, params)             -> awaitable JSON result
register(method, handler)        -> unregister function
emit(name, data)                 -> awaitable local send completion
on(name, listener)               -> unsubscribe function
```

**Request:** `register` returns without running the handler. The peer's `call` waits for the matching result or error, including anything the handler itself awaits:

```js
const unregister = webBridge.register('ui.getTheme', async () => {
  const theme = await readTheme()
  return { theme }
})

const result = await nativeBridge.call('ui.getTheme', null)
```

**Event:** `on` also returns immediately. Awaiting `emit` confirms only local submission to the transport; it does not wait for the listener to receive or handle the event:

```js
const unsubscribe = nativeBridge.on('ui.themeChanged', renderTheme)
await webBridge.emit('ui.themeChanged', { theme: 'dark' })
```

In both examples, register or subscribe before readiness if needed, but send only after initialization succeeds. Cleanup functions affect future deliveries, do not cancel active work, and are safe to call more than once.

| Operation | Other guarantees |
| --- | --- |
| `call` | Calls may overlap and finish out of order. Pending calls settle on a matching response, transport error, or session closure (`close()`). Canceling a caller's wait stops local waiting without closing the session. Callers enforce deadlines externally if needed. No automatic retry. |
| `register` | One handler per method. A duplicate registration fails synchronously with `INVALID_ARGUMENT` without replacing the existing handler. A call with no matching handler fails with `METHOD_NOT_FOUND`. |
| `emit` / `on` | An event may have multiple listeners. Listener results are ignored; listener failures are isolated and reported via diagnostics. Events received without a listener are not stored or replayed. |

## Initialization

| Operation | Contract |
| --- | --- |
| `initialize()` | Arm the transport (if not already armed) and start the handshake. Await success or failure, not just transport installation. Repeated calls share one attempt; canceling one caller's wait does not abort the shared handshake; already ready completes immediately; closed fails with `SESSION_CLOSED`. |
| `isReady()` | Return the current state synchronously. `false` does not mean unsupported, and `true` does not guarantee that a later send will succeed. |
| `onReady(listener)` | Subscribe to success without starting initialization. Notify once, immediately if already ready. Return a cleanup function; do not report failures through the callback. |
| `onClose(listener)` | Subscribe to session closure (from `close()` or fatal transport failure). Notify once with the closing `BridgeError`, immediately if already closed. Return a cleanup function. |

All SDKs accept an optional `onDiagnostic` callback that receives structured metadata (`kind`, `session`, `id`, `method`, `event`, `code`, `reason`) without parameters, results, or full URLs. When `onDiagnostic` is omitted, each SDK emits a metadata-only default warning log for high-signal failures and drops (`handshake_failed`, `message_dropped`, `port_offer_skipped`, `handler_failed`, `listener_failed`). Native SDKs also accept an optional `trustedOrigin` filter (disabled by default). On Web, `isBridgeAvailable()` synchronously reports whether a supported native v1 transport is present, and `createWebViewBridge({ fallback: 'noop' })` degrades safely when running outside a native WebView.

Startup owns initialization and handles failure by awaiting it. Skip initialization if Bridge is known to be unavailable (or pass `fallback: 'noop'` on Web); if called anyway in default mode, fail with `BRIDGE_UNAVAILABLE`. The bridge does not impose an internal handshake timeout: close the bridge on page load failure, navigation away, or teardown so pending `initialize()` callers reject with `SESSION_CLOSED` (or enforce a deadline in the caller if desired). Bridge readiness does not imply that application data has loaded.

**SPA startup without hidden queues:** Mount routes and register initial handlers before calling `initialize()` (do not top-level `await bridge.initialize()` before mounting, which delays rendering and deadlocks HarmonyOS `onPageEnd` port offers). For one-shot lifecycle events (such as `page.loaded`), schedule them with `bridge.onReady(() => { void bridge.emit(...) })`; for high-frequency streams (such as per-frame scroll or animation updates), guard with `if (bridge.isReady())`.

| Session state | `call` / `emit` | `register` / `on` / `onReady` | `onClose` |
| --- | --- | --- | --- |
| Not started or initializing | Fail with `NOT_CONNECTED`; do not queue. | Register locally. | Register locally. |
| Ready | Send normally. | Register normally; `onReady` notifies immediately. | Register locally. |
| Closed | Fail with `SESSION_CLOSED`, including calls still waiting for a response. | Reject new registrations (`SESSION_CLOSED`). | Notify immediately with closing error. |

## Values and Errors

- **Decoded values only.** Accept `null`, booleans, finite numbers, strings, arrays, and objects with string keys on all platforms. Use `null` for absent parameters, results, or event data. A string is a value; do not parse it again. Core APIs require no serializable application models; iOS (`Codable`) and Android (`kotlinx.serialization`) also provide opt-in typed extensions with consistent codec error codes (`ENCODE_ERROR`, `INVALID_RESPONSE`, `INVALID_PARAMS`, and `listener_failed` with `reason: "decode_failed"`).
- **Validate at the right layer.** The SDK validates JSON and envelopes; the application validates method-specific fields. Invalid local arguments (empty method/event names, duplicate `register`, or invalid `trustedOrigin`) fail synchronously with `BridgeError` (`INVALID_ARGUMENT`). A handler can report `INVALID_PARAMS` or a safe application error with `code` and `message`. Unexpected handler exceptions become `HANDLER_ERROR`. Branch on `code`, not `message`; see the [protocol error codes](protocol.md#errors).
