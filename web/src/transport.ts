export interface BridgeTransport {
  send(text: string): void | Promise<void>
  onMessage(receive: (text: string) => boolean): () => void
}

type Endpoint = { postMessage(text: string): void; onmessage?: ((event: MessageEvent) => void) | null }
type HarmonyBinding = { port?: MessagePort; onPort?: (port: MessagePort) => void }

export type BridgeWindow = Pick<Window, 'addEventListener' | 'removeEventListener'> & {
  webkit?: { messageHandlers?: { webViewBridgeV1?: Endpoint } }
  __webViewBridgeAndroidV1?: Endpoint
  __webViewBridgeHarmonyV1?: HarmonyBinding
  __receiveWebViewBridgeV1?: (text: string) => boolean
}

/** Pure synchronous check for a supported native v1 transport without mutating window globals. */
export function hasNativeTransport(view?: BridgeWindow): boolean {
  if (!view) return false
  if (typeof view.webkit?.messageHandlers?.webViewBridgeV1?.postMessage === 'function') return true
  if (typeof view.__webViewBridgeAndroidV1?.postMessage === 'function') return true
  return view.__webViewBridgeHarmonyV1 !== undefined
}

export function browserTransport(view: BridgeWindow): BridgeTransport | undefined {
  const ios = view.webkit?.messageHandlers?.webViewBridgeV1
  if (typeof ios?.postMessage === 'function') {
    return {
      send: text => ios.postMessage(text),
      onMessage(receive) {
        view.__receiveWebViewBridgeV1 = receive
        return () => {
          if (view.__receiveWebViewBridgeV1 === receive) delete view.__receiveWebViewBridgeV1
        }
      },
    }
  }

  const android = view.__webViewBridgeAndroidV1
  if (typeof android?.postMessage === 'function') {
    return {
      send: text => android.postMessage(text),
      onMessage(receive) {
        const handler = (event: MessageEvent) => {
          if (typeof event.data === 'string') receive(event.data)
        }
        android.onmessage = handler
        return () => {
          if (android.onmessage === handler) android.onmessage = null
        }
      },
    }
  }

  const harmony = view.__webViewBridgeHarmonyV1
  if (!harmony) return
  let port: MessagePort | undefined
  let closed = false
  let portPromise: Promise<MessagePort> | undefined
  let resolvePort: ((value: MessagePort) => void) | undefined
  let rejectPort: ((error: Error) => void) | undefined

  const waitForPort = (): Promise<MessagePort> => {
    if (port) return Promise.resolve(port)
    if (closed) return Promise.reject(new Error('Transport closed'))
    if (!portPromise) {
      portPromise = new Promise<MessagePort>((resolve, reject) => {
        resolvePort = resolve
        rejectPort = reject
      })
    }
    return portPromise
  }

  return {
    async send(text) {
      const target = await waitForPort()
      target.postMessage(text)
    },
    onMessage(receive) {
      closed = false
      const attach = (next: MessagePort) => {
        if (closed) return
        port = next
        port.onmessage = event => {
          if (typeof event.data === 'string') receive(event.data)
        }
        resolvePort?.(port)
        resolvePort = undefined
        rejectPort = undefined
        portPromise = undefined
      }
      harmony.onPort = attach
      if (harmony.port) attach(harmony.port)
      return () => {
        closed = true
        if (harmony.onPort === attach) delete harmony.onPort
        rejectPort?.(new Error('Transport closed'))
        resolvePort = undefined
        rejectPort = undefined
        portPromise = undefined
        port?.close()
        port = undefined
      }
    },
  }
}
