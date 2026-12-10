import { Bridge, BridgeError, type JSONValue, type WebViewBridge, type WebViewBridgeOptions } from './bridge.ts'
import { browserTransport, hasNativeTransport } from './transport.ts'

export {
  BridgeError,
  type BridgeDiagnostic,
  type BridgeDiagnosticKind,
  type JSONValue,
  type WebViewBridge,
  type WebViewBridgeOptions,
} from './bridge.ts'

const noopCleanup = () => {}

/** Reports synchronously whether a supported native v1 transport is installed in this window. */
export function isBridgeAvailable(): boolean {
  return typeof window !== 'undefined' && hasNativeTransport(window)
}

function createNoopWebViewBridge(): WebViewBridge {
  return {
    initialize: () => Promise.resolve(),
    isReady: () => false,
    onReady: () => noopCleanup,
    onClose: () => noopCleanup,
    register(method: string) {
      if (typeof method !== 'string' || method.length === 0) {
        throw new BridgeError('INVALID_ARGUMENT', 'Invalid or duplicate method')
      }
      return noopCleanup
    },
    on(name: string) {
      if (typeof name !== 'string' || name.length === 0) {
        throw new BridgeError('INVALID_ARGUMENT', 'Invalid event name')
      }
      return noopCleanup
    },
    call: <R = JSONValue>(): Promise<R> =>
      Promise.reject(new BridgeError('BRIDGE_UNAVAILABLE', 'No v1 transport installed')),
    emit(name: string) {
      if (typeof name !== 'string' || name.length === 0) {
        return Promise.reject(new BridgeError('INVALID_ARGUMENT', 'Invalid event name'))
      }
      return Promise.resolve()
    },
    close() {},
  }
}

/** Create once at main-document startup and reuse across SPA routes. The bridge closes on `pagehide`. */
export function createWebViewBridge(options?: WebViewBridgeOptions): WebViewBridge {
  const view = typeof window === 'undefined' ? undefined : window
  const transport = view && browserTransport(view)
  if (!transport && options?.fallback === 'noop') return createNoopWebViewBridge()
  const bridge = new Bridge(transport, options)
  if (!view) return bridge
  const close = bridge.close.bind(bridge)
  bridge.close = () => {
    view.removeEventListener('pagehide', bridge.close)
    close()
  }
  view.addEventListener('pagehide', bridge.close, { once: true })
  return bridge
}
