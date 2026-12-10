# Web SDK

Install directly from Git via pnpm/npm, for example `"@kiri/webview-bridge": "github:Kiri-Innovation/webview-bridge#<tag-or-commit>"` (or reference the repository root with a local `file:` dependency). The root `package.json` packs only `web/src` and exports TypeScript source for the consumer's bundler.

```ts
import { createWebViewBridge } from '@kiri/webview-bridge'

const bridge = createWebViewBridge({
  fallback: 'noop', // Safe no-op in desktop browsers (call() still rejects with BRIDGE_UNAVAILABLE)
})
const unregister = bridge.register('ui.getTheme', async () => ({ theme: 'dark' }))
const unclose = bridge.onClose(error => console.info('closed:', error.code))
const unready = bridge.onReady(() => {
  void bridge.emit('page.ready', null)
})

// Mount routes & register initial handlers BEFORE starting the handshake.
// Do not block document load with top-level `await bridge.initialize()` (deadlocks HarmonyOS onPageEnd).
void bridge.initialize()
```

### Startup & Browser Development

- **SPA startup order**: wait for your router/initial route to mount and call `register(...)` before calling `bridge.initialize()`, so early native RPCs never hit `METHOD_NOT_FOUND`.
- **No hidden event queue**:
  - One-shot lifecycle events (`page.loaded`, `content.ready`, etc.): schedule via `bridge.onReady(() => { void bridge.emit(...) })` (runs immediately if already ready, or once on handshake completion; dispose the returned cleanup on unmount).
  - High-frequency streams (e.g. per-frame scroll or animation updates): guard with `if (bridge.isReady()) void bridge.emit(...)`.
- **No-host fallback**: pass `{ fallback: 'noop' }` to `createWebViewBridge` so desktop browser dev works without scattering `if (!isBridgeAvailable())` checks. In `noop` mode, `initialize()`, `emit()`, `register()`, `on()`, `onReady()`, `onClose()`, and `close()` succeed silently with `isReady() === false`, while `call()` rejects with `BridgeError('BRIDGE_UNAVAILABLE', ...)`.
- **Optional TypeScript generics**: `call<Result>(method, params?)`, `on<Payload>(name, listener)`, and `register<Params, Result>(method, handler)` accept optional type parameters; `params` and `data` default to `null`.
- **Diagnostics**: when `onDiagnostic` is omitted, critical failures and dropped frames (`handshake_failed`, `message_dropped`, `handler_failed`, `listener_failed`) emit a metadata-only `console.warn`.

`call` waits for the peer; `emit` waits only for transport submission. `register`, `on`, `onReady`, and `onClose` return local cleanup functions. `isReady()` is a snapshot. Invalid local arguments (empty method/event name, duplicate `register`) throw `BridgeError` with code `INVALID_ARGUMENT`. In default mode (`fallback: 'throw'`), handle a rejected `initialize()` in startup, including `BRIDGE_UNAVAILABLE` when no v1 transport is installed. Never fall back to legacy entry points as a v1 transport.

Create one bridge at document startup. Route components should dispose their own registrations and subscriptions without closing the document's bridge. `close()` ends the session; the factory also closes on `pagehide`. A restored document needs a fresh binding and handshake.

The SDK selects the native entry by presence, not user agent, and does not enforce iframe or origin restrictions on its own. See the [shared API contract](../docs/api.md).
