import { JSON as ArkJSON } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';

/** A decoded JSON value, not an arbitrary ArkTS object. Validate application-specific fields. */
export type JsonValue = Object | null;
export type BridgeHandler = (params: JsonValue) => JsonValue | Promise<JsonValue>;
export type BridgeListener = (data: JsonValue) => void;
export type BridgeCloseListener = (error: BridgeError) => void;
export type BridgeCleanup = () => void;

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
  | 'port_offered'
  | 'port_offer_skipped';

/** Metadata-only diagnostic event. Never includes parameters, results, event payloads, or full URLs. */
export interface BridgeDiagnostic {
  kind: BridgeDiagnosticKind;
  session?: string;
  id?: string;
  method?: string;
  event?: string;
  code?: string;
  reason?: string;
}

/** Configuration for a `WebViewBridge` or `BridgeSession` instance. */
export interface WebViewBridgeOptions {
  /** Optional origin filter (e.g. `"https://example.com"`). Omit to allow any origin. */
  trustedOrigin?: string;
  /** Optional metadata-only diagnostic hook. */
  onDiagnostic?: (event: BridgeDiagnostic) => void;
}

/** A bridge failure or an error thrown by a handler. Branch on `code`, not `message`. */
export class BridgeError extends Error {
  readonly code: string;

  constructor(code: string, message: string) {
    super(message);
    this.code = code;
  }
}

interface Envelope {
  version: number;
  session: string;
  type: string;
  id?: string;
  method?: string;
  params?: JsonValue;
  result?: JsonValue;
  error?: ErrorPayload;
  name?: string;
  data?: JsonValue;
}

interface ErrorPayload {
  code: string;
  message: string;
}

interface Pending {
  method: string;
  resolve: (value: JsonValue) => void;
  reject: (error: BridgeError) => void;
}

export interface BridgeTransport {
  onMessage(receive: (text: string) => void): void;
  send(text: string): void;
  close(): void;
}

class HandlerEntry {
  readonly handler: BridgeHandler;
  constructor(handler: BridgeHandler) { this.handler = handler; }
}

enum State { Idle, Initializing, Ready, Closed }

export class BridgeSession {
  private readonly transport: BridgeTransport;
  private readonly onDiagnostic?: (event: BridgeDiagnostic) => void;
  private state: State = State.Idle;
  private session: string = '';
  private closeReason?: BridgeError;
  private sequence: number = 0;
  private token: number = 0;
  private initialization?: Promise<void>;
  private readyResolve?: () => void;
  private readyReject?: (error: BridgeError) => void;
  private readonly pending: Map<string, Pending> = new Map();
  private readonly handlers: Map<string, HandlerEntry> = new Map();
  private readonly listeners: Map<string, Map<number, BridgeListener>> = new Map();
  private readonly readyListeners: Map<number, () => void> = new Map();
  private readonly closeListeners: Map<number, BridgeCloseListener> = new Map();

  constructor(transport: BridgeTransport, options?: WebViewBridgeOptions) {
    this.transport = transport;
    this.onDiagnostic = options?.onDiagnostic;
  }

  protected isInitializing(): boolean { return this.state === State.Initializing; }

  protected logWarning(message: string): void {
    try {
      hilog.warn(0x0000, 'WebViewBridge', '%{public}s', message);
    } catch (_) { /* Best-effort diagnostic logging. */ }
  }

  private shouldWarnByDefault(kind: BridgeDiagnosticKind): boolean {
    return kind === 'handshake_failed'
      || kind === 'message_dropped'
      || kind === 'port_offer_skipped'
      || kind === 'handler_failed'
      || kind === 'listener_failed';
  }

  private formatWarning(
    kind: BridgeDiagnosticKind,
    id?: string,
    method?: string,
    event?: string,
    code?: string,
    reason?: string
  ): string {
    let text = '[WebViewBridge] ' + kind;
    if (reason !== undefined && reason.length > 0) text += ' reason=' + reason;
    if (code !== undefined && code.length > 0) text += ' code=' + code;
    if (method !== undefined && method.length > 0) text += ' method=' + method;
    if (event !== undefined && event.length > 0) text += ' event=' + event;
    if (id !== undefined && id.length > 0) text += ' id=' + id;
    return text;
  }

  protected emitDiagnostic(
    kind: BridgeDiagnosticKind,
    id?: string,
    method?: string,
    event?: string,
    code?: string,
    reason?: string
  ): void {
    const hook = this.onDiagnostic;
    if (hook === undefined) {
      if (this.shouldWarnByDefault(kind)) {
        this.logWarning(this.formatWarning(kind, id, method, event, code, reason));
      }
      return;
    }
    const payload: BridgeDiagnostic = { kind: kind };
    if (this.session.length > 0) payload.session = this.session;
    if (id !== undefined && id.length > 0) payload.id = id;
    if (method !== undefined && method.length > 0) payload.method = method;
    if (event !== undefined && event.length > 0) payload.event = event;
    if (code !== undefined && code.length > 0) payload.code = code;
    if (reason !== undefined && reason.length > 0) payload.reason = reason;
    try { hook(payload); } catch (_) { /* Diagnostics must never break protocol flow. */ }
  }

  /** Start before mounting the Web component and await after mounting. Repeated calls share one handshake. */
  initialize(): Promise<void> {
    if (this.state === State.Closed) return Promise.reject(this.closedError());
    const existing = this.initialization;
    if (existing !== undefined) return existing;
    this.state = State.Initializing;
    this.transport.onMessage((text: string): void => this.receive(text));
    this.emitDiagnostic('handshake_started');
    this.initialization = new Promise<void>((resolve, reject) => {
      this.readyResolve = resolve;
      this.readyReject = reject;
    });
    return this.initialization;
  }

  /** Reports whether the handshake is complete, not whether the page or application data is ready. */
  isReady(): boolean { return this.state === State.Ready; }

  /** Runs on handshake success (immediately if already ready) and returns an unsubscribe function. Await initialization for failures. */
  onReady(listener: () => void): BridgeCleanup {
    this.checkOpen();
    if (this.isReady()) { this.notifyReady(listener); return (): void => {}; }
    const token = ++this.token;
    this.readyListeners.set(token, listener);
    return (): void => { this.readyListeners.delete(token); };
  }

  /** Runs once when the session closes (immediately if already closed) and returns an unsubscribe function. */
  onClose(listener: BridgeCloseListener): BridgeCleanup {
    if (this.state === State.Closed) {
      this.notifyClose(listener, this.closeReason ?? this.closedError());
      return (): void => {};
    }
    const token = ++this.token;
    this.closeListeners.set(token, listener);
    return (): void => { this.closeListeners.delete(token); };
  }

  /** Registers one handler per method, even before readiness. Unregistering does not stop a running handler. */
  register(method: string, handler: BridgeHandler): BridgeCleanup {
    this.checkOpen();
    if (method.length === 0 || this.handlers.has(method)) {
      throw new BridgeError('INVALID_ARGUMENT', 'Invalid or duplicate method');
    }
    const entry = new HandlerEntry(handler);
    this.handlers.set(method, entry);
    this.emitDiagnostic('handler_registered', undefined, method);
    return (): void => {
      if (this.handlers.get(method) === entry) {
        this.handlers.delete(method);
        this.emitDiagnostic('handler_unregistered', undefined, method);
      }
    };
  }

  /** Subscribes even before readiness and returns an unsubscribe function. Events are not replayed. */
  on(name: string, listener: BridgeListener): BridgeCleanup {
    this.checkOpen();
    if (name.length === 0) throw new BridgeError('INVALID_ARGUMENT', 'Invalid event name');
    const group = this.listeners.get(name) ?? new Map<number, BridgeListener>();
    this.listeners.set(name, group);
    const token = ++this.token;
    group.set(token, listener);
    return (): void => { if (group.delete(token) && group.size === 0) this.listeners.delete(name); };
  }

  /** Waits for the peer's JSON result. Requires readiness; fails with `SESSION_CLOSED` if the session closes. */
  async call(method: string, params: JsonValue = null): Promise<JsonValue> {
    this.checkReady();
    if (method.length === 0) throw new BridgeError('INVALID_ARGUMENT', 'Invalid method name');
    const id = String(++this.sequence);
    const request: Envelope = { version: 1, session: this.session, type: 'request', id: id, method: method, params: params };
    this.emitDiagnostic('call_started', id, method);
    return new Promise<JsonValue>((resolve, reject) => {
      this.pending.set(id, { method: method, resolve: resolve, reject: reject });
      try {
        this.send(request);
      } catch (error) {
        this.fail(id, error instanceof BridgeError ? error : new BridgeError('TRANSPORT_ERROR', 'Could not send request'));
      }
    });
  }

  /** Sends a one-way event after readiness. Completion means local submission, not delivery or handling by the peer. */
  async emit(name: string, data: JsonValue = null): Promise<void> {
    this.checkReady();
    if (name.length === 0) throw new BridgeError('INVALID_ARGUMENT', 'Invalid event name');
    this.send({ version: 1, session: this.session, type: 'event', name: name, data: data });
  }

  /** Closes the port. Call before replacing or reloading the document, or on teardown. Pending calls fail with `SESSION_CLOSED`. */
  close(): void { this.end(this.closedError()); }

  private receive(text: string): void {
    if (this.state === State.Closed) {
      this.emitDiagnostic('message_dropped', undefined, undefined, undefined, undefined, 'closed');
      return;
    }
    let parsed: Object | null;
    try { parsed = ArkJSON.parse(text); } catch (_) {
      this.emitDiagnostic('message_dropped', undefined, undefined, undefined, undefined, 'invalid_json');
      return;
    }
    if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
      this.emitDiagnostic('message_dropped', undefined, undefined, undefined, undefined, 'invalid_frame');
      return;
    }
    const frame = parsed as Envelope;
    if (frame.version !== 1) {
      this.emitDiagnostic('message_dropped', undefined, undefined, undefined, undefined, 'unsupported_version');
      return;
    }
    if (typeof frame.session !== 'string' || frame.session.length === 0) {
      this.emitDiagnostic('message_dropped', undefined, undefined, undefined, undefined, 'invalid_frame');
      return;
    }

    if (frame.type === 'ready') {
      if (this.state !== State.Initializing) {
        this.emitDiagnostic('message_dropped', undefined, undefined, undefined, undefined,
          this.state === State.Idle ? 'not_ready' : 'duplicate_ready');
        return;
      }
      if (this.session.length !== 0) {
        this.emitDiagnostic('message_dropped', undefined, undefined, undefined, undefined, 'duplicate_ready');
        return;
      }
      this.session = frame.session;
      try {
        this.send({ version: 1, session: this.session, type: 'readyAck' });
      } catch (error) {
        const failure = error instanceof BridgeError ? error : new BridgeError('TRANSPORT_ERROR', 'Could not confirm readiness');
        this.emitDiagnostic('handshake_failed', undefined, undefined, undefined, failure.code, 'send_ready_ack_failed');
        this.end(failure);
        return;
      }
      this.state = State.Ready;
      this.emitDiagnostic('handshake_ready');
      this.readyResolve?.();
      this.readyResolve = undefined;
      this.readyReject = undefined;
      const callbacks = Array.from(this.readyListeners.values());
      this.readyListeners.clear();
      for (const listener of callbacks) {
        if (!this.isReady()) break;
        this.notifyReady(listener);
      }
      return;
    }

    if (frame.session !== this.session) {
      this.emitDiagnostic('message_dropped', undefined, undefined, undefined, undefined, 'session_mismatch');
      return;
    }
    if (this.state !== State.Ready) {
      this.emitDiagnostic('message_dropped', undefined, undefined, undefined, undefined, 'not_ready');
      return;
    }

    const id = frame.id;
    if (frame.type === 'response') {
      if (typeof id !== 'string' || !this.pending.has(id)) {
        this.emitDiagnostic('message_dropped', typeof id === 'string' ? id : undefined, undefined, undefined, undefined, 'unknown_response');
        return;
      }
      const hasResult = ArkJSON.has(frame, 'result');
      const hasError = ArkJSON.has(frame, 'error');
      if (hasResult && !hasError) {
        const entry = this.take(id);
        if (entry !== undefined) {
          this.emitDiagnostic('call_succeeded', id, entry.method);
          entry.resolve(frame.result ?? null);
        }
      } else {
        const failure = frame.error;
        if (!hasResult && hasError && failure !== undefined && typeof failure.code === 'string' && failure.code.length > 0 &&
            typeof failure.message === 'string') {
          this.fail(id, new BridgeError(failure.code, failure.message));
        } else {
          this.fail(id, new BridgeError('INVALID_RESPONSE', 'Invalid response envelope'));
        }
      }
    } else if (frame.type === 'request') {
      if (typeof id !== 'string' || id.length === 0) {
        this.emitDiagnostic('message_dropped', undefined, undefined, undefined, undefined, 'invalid_frame');
        return;
      }
      void this.handle(id, frame);
    } else if (frame.type === 'event') {
      if (typeof frame.name !== 'string' || frame.name.length === 0 || !ArkJSON.has(frame, 'data')) {
        this.emitDiagnostic('message_dropped', undefined, undefined, undefined, undefined, 'invalid_frame');
        return;
      }
      const eventName = frame.name;
      const group = this.listeners.get(eventName);
      if (group !== undefined) {
        const callbacks = Array.from(group.values());
        for (const listener of callbacks) {
          if (!this.isReady()) break;
          try { listener(frame.data ?? null); }
          catch (_) { this.emitDiagnostic('listener_failed', undefined, undefined, eventName); }
        }
      }
    } else {
      this.emitDiagnostic('message_dropped', undefined, undefined, undefined, undefined, 'invalid_frame');
    }
  }

  private async handle(id: string, frame: Envelope): Promise<void> {
    if (this.isClosed()) return;
    const method = typeof frame.method === 'string' && frame.method.length > 0 ? frame.method : undefined;
    let result: JsonValue;
    try {
      if (method === undefined || !ArkJSON.has(frame, 'params')) {
        throw new BridgeError('INVALID_REQUEST', 'Invalid request envelope');
      }
      const entry = this.handlers.get(method);
      if (entry === undefined) throw new BridgeError('METHOD_NOT_FOUND', 'No registered handler');
      result = await entry.handler(frame.params ?? null);
    } catch (cause) {
      const failure = cause instanceof BridgeError ? cause : new BridgeError('HANDLER_ERROR', 'Handler failed');
      this.emitDiagnostic('handler_failed', id, method, undefined, failure.code);
      this.sendFailure(id, failure);
      return;
    }
    if (this.isClosed()) return;
    try {
      this.send({ version: 1, session: this.session, type: 'response', id: id, result: result });
    } catch (error) {
      if (error instanceof BridgeError && error.code === 'ENCODE_ERROR') {
        this.emitDiagnostic('handler_failed', id, method, undefined, error.code);
        this.sendFailure(id, error);
      } else {
        this.emitDiagnostic('handler_failed', id, method, undefined, undefined, 'send_response_failed');
      }
    }
  }

  private sendFailure(id: string, error: BridgeError): void {
    if (this.state === State.Closed) return;
    const code = error.code.length === 0 ? 'HANDLER_ERROR' : error.code;
    try {
      this.send({ version: 1, session: this.session, type: 'response', id: id, error: { code: code, message: error.message } });
    } catch (_) {
      this.emitDiagnostic('handler_failed', id, undefined, undefined, code, 'send_response_failed');
    }
  }

  private send(frame: Envelope): void {
    this.checkOpen();
    let text: string;
    try {
      text = ArkJSON.stringify(frame, (_key: string, value: Object | null): Object | null => {
        if (value === undefined || typeof value === 'function' || typeof value === 'bigint') {
          throw new Error('Invalid JSON value');
        }
        if (typeof value === 'number' && !Number.isFinite(value)) {
          throw new Error('Invalid JSON number');
        }
        return value;
      });
    } catch (_) {
      throw new BridgeError('ENCODE_ERROR', 'Message cannot be encoded as JSON');
    }
    try { this.transport.send(text); }
    catch (_) { throw new BridgeError('TRANSPORT_ERROR', 'Could not post to the Web document'); }
  }

  private take(id: string): Pending | undefined {
    const entry = this.pending.get(id);
    if (entry === undefined) return undefined;
    this.pending.delete(id);
    return entry;
  }

  private fail(id: string, error: BridgeError): void {
    const entry = this.take(id);
    if (entry === undefined) return;
    this.emitDiagnostic('call_failed', id, entry.method, undefined, error.code);
    entry.reject(error);
  }

  protected end(error: BridgeError): void {
    if (this.state === State.Closed) return;
    this.state = State.Closed;
    this.closeReason = error;
    this.readyReject?.(error);
    this.readyResolve = undefined;
    this.readyReject = undefined;
    Array.from(this.pending.keys()).forEach((id: string) => this.fail(id, this.closedError()));
    const closeCallbacks = Array.from(this.closeListeners.values());
    this.readyListeners.clear();
    this.closeListeners.clear();
    this.handlers.clear();
    this.listeners.clear();
    this.transport.close();
    this.emitDiagnostic('session_closed', undefined, undefined, undefined, error.code);
    for (const listener of closeCallbacks) {
      this.notifyClose(listener, error);
    }
  }

  private notifyReady(listener: () => void): void {
    try { listener(); } catch (_) { this.emitDiagnostic('listener_failed', undefined, undefined, 'onReady'); }
  }

  private notifyClose(listener: BridgeCloseListener, error: BridgeError): void {
    try { listener(error); } catch (_) { this.emitDiagnostic('listener_failed', undefined, undefined, 'onClose'); }
  }

  private isClosed(): boolean { return this.state === State.Closed; }
  private checkOpen(): void { if (this.state === State.Closed) throw this.closedError(); }
  private checkReady(): void {
    this.checkOpen();
    if (!this.isReady()) throw new BridgeError('NOT_CONNECTED', 'Bridge handshake is not complete');
  }

  private closedError(): BridgeError { return new BridgeError('SESSION_CLOSED', 'Bridge session closed'); }
}
