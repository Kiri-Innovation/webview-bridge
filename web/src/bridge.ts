import type { BridgeTransport } from './transport.ts'

/** A decoded JSON value, not an encoded message. Numbers must be finite. */
export type JSONValue = null | boolean | number | string | JSONValue[] | { [key: string]: JSONValue }
type Handler = (params: JSONValue) => JSONValue | Promise<JSONValue>
type Listener = (data: JSONValue) => void
type CloseListener = (error: BridgeError) => void
type Cleanup = () => void

export type BridgeDiagnosticKind =
  | 'handshake_started'
  | 'handshake_ready'
  | 'handshake_failed'
  | 'session_closed'
  | 'call_started'
  | 'call_succeeded'
  | 'call_failed'
  | 'handler_registered'
  | 'handler_unregistered'
  | 'handler_failed'
  | 'listener_failed'
  | 'message_dropped'

/** Metadata-only diagnostic event. Never includes parameters, results, event payloads, or full URLs. */
export interface BridgeDiagnostic {
  readonly kind: BridgeDiagnosticKind
  readonly session?: string
  readonly id?: string
  readonly method?: string
  readonly event?: string
  readonly code?: string
  readonly reason?: string
}

export interface WebViewBridgeOptions {
  /** Optional metadata-only diagnostic hook. When omitted, high-signal failures and drops warn via `console.warn`. */
  readonly onDiagnostic?: (event: BridgeDiagnostic) => void
  /**
   * Behavior for `createWebViewBridge()` when no native v1 transport is installed (e.g. desktop browser dev).
   * - `'throw'` (default): `initialize()` rejects with `BRIDGE_UNAVAILABLE` and closes the session.
   * - `'noop'`: returns a no-op bridge where lifecycle/event/register APIs succeed silently (`isReady()` stays `false`)
   *   and `call()` rejects with `BRIDGE_UNAVAILABLE`.
   */
  readonly fallback?: 'throw' | 'noop'
}

/** A bridge failure or an error thrown by a handler. Branch on `code`, not `message`. */
export class BridgeError extends Error {
  readonly code: string

  constructor(code: string, message: string) {
    super(message)
    this.code = code
    this.name = 'BridgeError'
  }
}

/** A session for one WebView document. A closed session cannot be initialized again. */
export interface WebViewBridge {
  /** Call during document startup and await the native acknowledgment. Repeated calls share one handshake. */
  initialize(): Promise<void>
  /** Reports whether the handshake is complete, not whether the page or application data is ready. */
  isReady(): boolean
  /** Runs on handshake success (immediately if already ready) and returns an unsubscribe function. Await initialization for failures. */
  onReady(listener: () => void): Cleanup
  /** Runs once when the session closes (immediately if already closed) and returns an unsubscribe function. */
  onClose(listener: CloseListener): Cleanup
  /** Waits for the peer's JSON result. Requires readiness; fails with `SESSION_CLOSED` if the session closes. */
  call<R = JSONValue>(method: string, params?: JSONValue): Promise<R>
  /** Registers one handler per method, even before readiness. Unregistering does not stop a running handler. */
  register<P = JSONValue, R = JSONValue>(method: string, handler: (params: P) => R | Promise<R>): Cleanup
  /** Sends a one-way event after readiness. Completion means local submission, not delivery or handling by the peer. */
  emit(name: string, data?: JSONValue): Promise<void>
  /** Subscribes even before readiness and returns an unsubscribe function. Events are not replayed. */
  on<T = JSONValue>(name: string, listener: (data: T) => void): Cleanup
  /** Detaches the transport. Pending calls fail with `SESSION_CLOSED`. */
  close(): void
}

type Pending = {
  method: string
  resolve: (value: JSONValue) => void
  reject: (error: BridgeError) => void
}

const closedError = () => new BridgeError('SESSION_CLOSED', 'Bridge session closed')
const isName = (value: unknown): value is string => typeof value === 'string' && value.length > 0
const isObject = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === 'object' && !Array.isArray(value)
const has = (object: object, key: string) => Object.prototype.hasOwnProperty.call(object, key)

function shouldWarnByDefault(kind: BridgeDiagnosticKind): boolean {
  return kind === 'handshake_failed' || kind === 'message_dropped' || kind === 'handler_failed' || kind === 'listener_failed'
}

function formatWarning(event: Omit<BridgeDiagnostic, 'session'>): string {
  const parts = [`[WebViewBridge] ${event.kind}`]
  if (event.reason) parts.push(`reason=${event.reason}`)
  if (event.code) parts.push(`code=${event.code}`)
  if (event.method) parts.push(`method=${event.method}`)
  if (event.event) parts.push(`event=${event.event}`)
  if (event.id) parts.push(`id=${event.id}`)
  return parts.join(' ')
}

function generateSessionId(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.getRandomValues === 'function') {
    return Array.from(crypto.getRandomValues(new Uint32Array(4)), n => n.toString(16).padStart(8, '0')).join('')
  }
  let out = ''
  for (let i = 0; i < 4; i++) out += Math.floor(Math.random() * 0x1_0000_0000).toString(16).padStart(8, '0')
  return out
}

function encode(message: object): string {
  try {
    return JSON.stringify(message, function (key, value: unknown) {
      const original: unknown = this[key]
      if (original === null || typeof original === 'string' || typeof original === 'boolean' ||
          (typeof original === 'number' && Number.isFinite(original))) return value
      if (typeof original === 'object' && (Array.isArray(original) ||
          Object.getPrototypeOf(original) === Object.prototype || Object.getPrototypeOf(original) === null)) return value
      throw new TypeError('Not a JSON value')
    })
  } catch {
    throw new BridgeError('ENCODE_ERROR', 'Message contains a value that cannot be encoded as JSON')
  }
}

export class Bridge implements WebViewBridge {
  private readonly session = generateSessionId()
  private readonly onDiagnostic?: (event: BridgeDiagnostic) => void
  private sequence = 0
  private state: 'idle' | 'initializing' | 'ready' | 'closed' = 'idle'
  private closeReason?: BridgeError
  private handlers = new Map<string, { fn: Handler }>()
  private listeners = new Map<string, Set<{ fn: Listener }>>()
  private readyListeners = new Set<{ fn: () => void }>()
  private closeListeners = new Set<{ fn: CloseListener }>()
  private pending = new Map<string, Pending>()
  private initialization?: Promise<void>
  private finishInitialization?: (error?: BridgeError) => void
  private detach?: Cleanup
  private readonly transport?: BridgeTransport

  constructor(transport?: BridgeTransport, options?: WebViewBridgeOptions) {
    this.transport = transport
    this.onDiagnostic = options?.onDiagnostic
  }

  initialize(): Promise<void> {
    if (this.state === 'closed') return Promise.reject(closedError())
    if (this.initialization) return this.initialization
    if (!this.transport) {
      const unavailable = new BridgeError('BRIDGE_UNAVAILABLE', 'No v1 transport installed')
      this.diagnose({ kind: 'handshake_failed', code: unavailable.code, reason: 'no_transport' })
      this.end(unavailable)
      return Promise.reject(unavailable)
    }
    this.state = 'initializing'
    this.diagnose({ kind: 'handshake_started' })
    this.initialization = new Promise((resolve, reject) => {
      this.finishInitialization = error => {
        error ? reject(error) : resolve()
      }
    })
    try {
      this.detach = this.transport.onMessage(text => this.receive(text))
      void this.send({ type: 'ready' }).catch(error => {
        const failure = error instanceof BridgeError ? error : new BridgeError('TRANSPORT_ERROR', 'Could not send ready')
        this.diagnose({ kind: 'handshake_failed', code: failure.code, reason: 'send_ready_failed' })
        this.end(failure)
      })
    } catch {
      const failure = new BridgeError('TRANSPORT_ERROR', 'Could not install the receiver')
      this.diagnose({ kind: 'handshake_failed', code: failure.code, reason: 'install_receiver_failed' })
      this.end(failure)
    }
    return this.initialization
  }

  isReady(): boolean { return this.state === 'ready' }

  onReady(fn: () => void): Cleanup {
    this.checkOpen()
    if (this.isReady()) {
      this.invokeListener('ready', fn)
      return () => {}
    }
    const entry = { fn }
    this.readyListeners.add(entry)
    return () => { this.readyListeners.delete(entry) }
  }

  onClose(fn: CloseListener): Cleanup {
    if (this.state === 'closed') {
      const reason = this.closeReason ?? closedError()
      this.invokeListener('close', () => fn(reason))
      return () => {}
    }
    const entry = { fn }
    this.closeListeners.add(entry)
    return () => { this.closeListeners.delete(entry) }
  }

  register<P = JSONValue, R = JSONValue>(method: string, handler: (params: P) => R | Promise<R>): Cleanup {
    this.checkOpen()
    if (!isName(method) || this.handlers.has(method)) {
      throw new BridgeError('INVALID_ARGUMENT', 'Invalid or duplicate method')
    }
    const entry = { fn: handler as unknown as Handler }
    this.handlers.set(method, entry)
    this.diagnose({ kind: 'handler_registered', method })
    return () => {
      if (this.handlers.get(method) !== entry) return
      this.handlers.delete(method)
      this.diagnose({ kind: 'handler_unregistered', method })
    }
  }

  on<T = JSONValue>(name: string, fn: (data: T) => void): Cleanup {
    this.checkOpen()
    if (!isName(name)) throw new BridgeError('INVALID_ARGUMENT', 'Invalid event name')
    const group = this.listeners.get(name) ?? new Set<{ fn: Listener }>()
    this.listeners.set(name, group)
    const entry = { fn: fn as unknown as Listener }
    group.add(entry)
    return () => {
      if (group.delete(entry) && group.size === 0) this.listeners.delete(name)
    }
  }

  async call<R = JSONValue>(method: string, params: JSONValue = null): Promise<R> {
    this.checkReady()
    if (!isName(method)) throw new BridgeError('INVALID_ARGUMENT', 'Invalid method name')
    const id = String(++this.sequence)
    this.diagnose({ kind: 'call_started', id, method })
    return new Promise<R>((resolve, reject) => {
      this.pending.set(id, { method, resolve: resolve as unknown as (value: JSONValue) => void, reject })
      void this.send({ type: 'request', id, method, params }).catch(error => {
        const failure = error instanceof BridgeError ? error : new BridgeError('TRANSPORT_ERROR', 'Could not send request')
        this.settle(id, failure)
      })
    })
  }

  async emit(name: string, data: JSONValue = null): Promise<void> {
    this.checkReady()
    if (!isName(name)) throw new BridgeError('INVALID_ARGUMENT', 'Invalid event name')
    await this.send({ type: 'event', name, data })
  }

  close(): void { this.end(closedError()) }

  private diagnose(event: Omit<BridgeDiagnostic, 'session'>) {
    if (!this.onDiagnostic) {
      if (shouldWarnByDefault(event.kind) && typeof console !== 'undefined' && typeof console.warn === 'function') {
        console.warn(formatWarning(event))
      }
      return
    }
    try { this.onDiagnostic({ session: this.session, ...event }) } catch { /* diagnostic hook must not break bridge */ }
  }

  private invokeListener(scope: string, fn: () => unknown, eventName?: string) {
    try {
      fn()
    } catch {
      this.diagnose({ kind: 'listener_failed', event: eventName, reason: scope })
    }
  }

  private notifyAsync(eventName: string, fn: () => unknown) {
    void Promise.resolve().then(fn).catch(() => {
      this.diagnose({ kind: 'listener_failed', event: eventName, reason: 'event' })
    })
  }

  private checkOpen() { if (this.state === 'closed') throw closedError() }

  private checkReady() {
    this.checkOpen()
    if (!this.isReady()) throw new BridgeError('NOT_CONNECTED', 'Bridge handshake is not complete')
  }

  private end(error: BridgeError) {
    if (this.state === 'closed') return
    this.state = 'closed'
    this.closeReason = error
    this.finishInitialization?.(error)
    this.finishInitialization = undefined
    this.detach?.()
    this.detach = undefined
    for (const id of Array.from(this.pending.keys())) this.settle(id, closedError())
    const closeCallbacks = [...this.closeListeners]
    this.handlers.clear()
    this.listeners.clear()
    this.readyListeners.clear()
    this.closeListeners.clear()
    this.diagnose({ kind: 'session_closed', code: error.code })
    for (const entry of closeCallbacks) this.invokeListener('close', () => entry.fn(error))
  }

  private async send(message: object) {
    this.checkOpen()
    const text = encode({ version: 1, session: this.session, ...message })
    try {
      if (!this.transport) throw new Error('Missing transport')
      await this.transport.send(text)
    } catch {
      throw this.state === 'closed' ? closedError() : new BridgeError('TRANSPORT_ERROR', 'Could not send bridge message')
    }
  }

  private settle(id: string, error?: BridgeError, value: JSONValue = null) {
    const entry = this.pending.get(id)
    if (!entry) return
    this.pending.delete(id)
    if (error) {
      this.diagnose({ kind: 'call_failed', id, method: entry.method, code: error.code })
      entry.reject(error)
    } else {
      this.diagnose({ kind: 'call_succeeded', id, method: entry.method })
      entry.resolve(value)
    }
  }

  private receive(text: string): boolean {
    if (this.state === 'closed') {
      this.diagnose({ kind: 'message_dropped', reason: 'closed' })
      return false
    }
    let frame: unknown
    try {
      frame = JSON.parse(text, (_, value: unknown) => {
        if (typeof value === 'number' && !Number.isFinite(value)) throw new TypeError('Invalid JSON number')
        return value
      })
    } catch {
      this.diagnose({ kind: 'message_dropped', reason: 'invalid_json' })
      return false
    }
    if (!isObject(frame)) {
      this.diagnose({ kind: 'message_dropped', reason: 'invalid_frame' })
      return false
    }
    if (frame.version !== 1) {
      this.diagnose({ kind: 'message_dropped', reason: 'unsupported_version' })
      return false
    }
    if (frame.session !== this.session) {
      this.diagnose({ kind: 'message_dropped', reason: 'session_mismatch' })
      return false
    }
    if (frame.type === 'readyAck') {
      if (this.state !== 'initializing') {
        this.diagnose({ kind: 'message_dropped', reason: 'duplicate_ready' })
        return false
      }
      this.state = 'ready'
      this.diagnose({ kind: 'handshake_ready' })
      this.finishInitialization?.()
      this.finishInitialization = undefined
      const listeners = [...this.readyListeners]
      this.readyListeners.clear()
      for (const entry of listeners) {
        if (!this.isReady()) break
        this.invokeListener('ready', entry.fn)
      }
      return true
    }
    if (!this.isReady()) {
      this.diagnose({ kind: 'message_dropped', reason: 'not_ready' })
      return false
    }
    const id = frame.id
    if (frame.type === 'response') {
      if (!isName(id) || !this.pending.has(id)) {
        this.diagnose({ kind: 'message_dropped', id: isName(id) ? id : undefined, reason: 'unknown_response' })
        return true
      }
      const error = frame.error
      if (has(frame, 'result') && !has(frame, 'error')) this.settle(id, undefined, frame.result as JSONValue)
      else if (!has(frame, 'result') && isObject(error) && isName(error.code) && typeof error.message === 'string') {
        this.settle(id, new BridgeError(error.code, error.message))
      } else this.settle(id, new BridgeError('INVALID_RESPONSE', 'Invalid response envelope'))
    } else if (frame.type === 'request' && isName(id)) {
      void this.handle(id, frame).catch(() => {
        this.diagnose({ kind: 'handler_failed', id, reason: 'send_response_failed' })
      })
    } else if (frame.type === 'event' && isName(frame.name) && has(frame, 'data')) {
      const eventName = frame.name
      for (const entry of Array.from(this.listeners.get(eventName) ?? [])) {
        this.notifyAsync(eventName, () => entry.fn(frame.data as JSONValue))
      }
    } else {
      this.diagnose({ kind: 'message_dropped', reason: 'invalid_frame' })
    }
    return true
  }

  private async handle(id: string, frame: Record<string, unknown>) {
    let payload: { result: JSONValue } | { error: { code: string; message: string } }
    const method = isName(frame.method) ? frame.method : undefined
    try {
      if (!method || !has(frame, 'params')) throw new BridgeError('INVALID_REQUEST', 'Invalid request envelope')
      const handler = this.handlers.get(method)
      if (!handler) throw new BridgeError('METHOD_NOT_FOUND', 'No registered handler')
      payload = { result: await handler.fn(frame.params as JSONValue) }
    } catch (cause) {
      const error = cause instanceof BridgeError && isName(cause.code) && typeof cause.message === 'string'
        ? { code: cause.code, message: cause.message }
        : { code: 'HANDLER_ERROR', message: 'Handler failed' }
      this.diagnose({ kind: 'handler_failed', id, method, code: error.code })
      payload = { error }
    }
    if (this.state === 'closed') return
    try {
      await this.send({ type: 'response', id, ...payload })
    } catch (cause) {
      if (!(cause instanceof BridgeError) || cause.code !== 'ENCODE_ERROR') throw cause
      this.diagnose({ kind: 'handler_failed', id, method, code: cause.code })
      await this.send({ type: 'response', id, error: { code: cause.code, message: cause.message } })
    }
  }
}
