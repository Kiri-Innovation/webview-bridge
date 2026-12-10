import { JSON as ArkJSON, util } from '@kit.ArkTS';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { describe, it, expect } from '@ohos/hypium';
import {
  BridgeDiagnostic,
  BridgeError,
  BridgeSession,
  BridgeTransport,
  JsonValue,
  WebViewBridgeOptions,
} from '../../../main/ets/BridgeSession';
import { normalizeTrustedOrigin } from '../../../main/ets/WebViewBridge';

interface Frame {
  version: number;
  type: string;
  id?: string;
  session: string;
  method?: string;
  params?: JsonValue;
  result?: JsonValue;
  error?: ErrorField;
}

interface ErrorField {
  code: string;
  message: string;
}

interface ResponseFixture {
  fields: Object;
  result?: JsonValue;
  errorCode?: string;
}

interface ResultFields {
  result: JsonValue;
}

const SESSION = 'test-web';
const PARAMS = ArkJSON.parse('{"scope":["viewport"]}');

class SpyBridgeSession extends BridgeSession {
  readonly warnings: string[] = [];

  constructor(transport: BridgeTransport, options?: WebViewBridgeOptions) {
    super(transport, options);
  }

  protected logWarning(message: string): void {
    this.warnings.push(message);
  }
}

class Peer implements BridgeTransport {
  private readonly sent: Frame[] = [];
  private receive?: (text: string) => void;
  private onSend?: () => void;
  armed: boolean = false;
  detached: boolean = false;

  get isEmpty(): boolean { return this.sent.length === 0; }

  onMessage(receive: (text: string) => void): void {
    this.armed = true;
    this.receive = receive;
  }

  send(text: string): void {
    this.sent.push(ArkJSON.parse(text) as Frame);
    const callback = this.onSend;
    this.onSend = undefined;
    callback?.();
  }

  waitForSend(): Promise<void> {
    return new Promise<void>(resolve => { this.onSend = resolve; });
  }

  close(): void {
    this.receive = undefined;
    this.detached = true;
  }

  take(type: string): Frame {
    const frame = this.sent.shift();
    if (frame === undefined || frame.type !== type) throw new Error('Expected outbound ' + type);
    return frame;
  }

  deliverRaw(text: string): void {
    this.receive?.(text);
  }

  deliver(type: string, fields: string = '', session: string = SESSION, version: number = 1): void {
    this.receive?.('{"version":' + String(version) + ',"session":' + ArkJSON.stringify(session) + ',"type":' + ArkJSON.stringify(type) +
      (fields.length > 0 ? ',' + fields : '') + '}');
  }

  respond(request: Frame, fields: Object, session: string = SESSION): void {
    const id = request.id;
    if (id === undefined) throw new Error('Request has no ID');
    const encoded = ArkJSON.stringify(fields);
    const extra = encoded.slice(1, -1);
    this.deliver('response', '"id":' + ArkJSON.stringify(id) + (extra.length > 0 ? ',' + extra : ''), session);
  }

  respondWithValue(request: Frame, result: JsonValue, session: string = SESSION): void {
    const fields: ResultFields = { result: result };
    this.respond(request, fields, session);
  }

  async start(options?: WebViewBridgeOptions): Promise<BridgeSession> {
    const bridge = new BridgeSession(this, options);
    const ready = bridge.initialize();
    this.deliver('ready');
    await ready;
    const ack = this.take('readyAck');
    expect(ack.version).assertEqual(1);
    expect(ack.session).assertEqual(SESSION);
    return bridge;
  }
}

function responseFixtures(): ResponseFixture[] {
  try {
    const context = abilityDelegatorRegistry.getAbilityDelegator().getAppContext().createModuleContext('webview_bridge_test');
    const bytes = context.resourceManager.getRawFileContentSync('responses.json');
    const text = util.TextDecoder.create('utf-8').decodeToString(bytes);
    return ArkJSON.parse(text) as ResponseFixture[];
  } catch (_) { throw new Error('Could not read the packaged response fixtures'); }
}

async function errorCode<T>(call: Promise<T>): Promise<string> {
  try { await call; }
  catch (error) {
    if (error instanceof BridgeError) return error.code;
    throw new Error('Expected BridgeError, got a different failure');
  }
  throw new Error('Expected a bridge error');
}

function syncErrorCode(fn: () => void): string {
  try { fn(); }
  catch (error) {
    if (error instanceof BridgeError) return error.code;
    throw new Error('Expected BridgeError, got a different failure');
  }
  throw new Error('Expected a bridge error');
}

export default function bridgeTest(): void {
  describe('BridgeSession', () => {
    it('accepts shared response fixtures through the ArkTS codec', 0, async () => {
      const fixtures = responseFixtures();
      expect(fixtures.length > 0).assertTrue();
      for (const fixture of fixtures) {
        const peer = new Peer();
        const bridge = await peer.start();
        try {
          const call = bridge.call('settings.get', PARAMS);
          const request = peer.take('request');
          const id = request.id;
          expect(typeof id === 'string' && id.length > 0).assertTrue();
          const expected: Frame = { version: 1, session: SESSION, type: 'request', id: id, method: 'settings.get', params: PARAMS };
          expect(request).assertDeepEquals(expected);
          peer.respond(request, fixture.fields);
          if (fixture.errorCode !== undefined) expect(await errorCode(call)).assertEqual(fixture.errorCode);
          else if (fixture.result === null) expect(await call).assertEqual(null);
          else expect(await call).assertDeepEquals(fixture.result);
        } finally {
          bridge.close();
        }
      }
    });

    it('blocks business messages until ready and defers arming to initialize', 0, async () => {
      const peer = new Peer();
      const bridge = new BridgeSession(peer);
      expect(peer.armed).assertFalse();
      let initialized = false;
      const ready = bridge.initialize();
      expect(peer.armed).assertTrue();
      ready.then(() => { initialized = true; }, () => {});
      try {
        expect(await errorCode(bridge.call('settings.get'))).assertEqual('NOT_CONNECTED');
        expect(await errorCode(bridge.emit('settings.changed'))).assertEqual('NOT_CONNECTED');
        expect(initialized).assertFalse();
        expect(bridge.isReady()).assertFalse();
        expect(peer.isEmpty).assertTrue();

        peer.deliver('ready');
        await ready;
        const ack = peer.take('readyAck');
        expect(ack.version).assertEqual(1);
        expect(ack.session).assertEqual(SESSION);
        expect(bridge.isReady()).assertTrue();
        await bridge.emit('settings.changed');
        peer.take('event');
      } finally {
        bridge.close();
      }
    });

    it('replies to an incoming request only after the handler finishes', 0, async () => {
      const peer = new Peer();
      const bridge = await peer.start();
      let release: (() => void) | undefined;
      const finish = new Promise<void>(resolve => { release = resolve; });
      try {
        let received: JsonValue | undefined;
        const result = ArkJSON.parse('{"theme":"dark"}');
        bridge.register('settings.get', async (value: JsonValue): Promise<JsonValue> => {
          received = value;
          await finish;
          return result;
        });
        const id = 'web-request';
        peer.deliver('request', '"id":"' + id + '","method":"settings.get","params":' + ArkJSON.stringify(PARAMS));
        expect(received).assertDeepEquals(PARAMS);
        expect(peer.isEmpty).assertTrue();

        const sent = peer.waitForSend();
        release?.();
        await sent;
        const expected: Frame = { version: 1, session: SESSION, type: 'response', id: id, result: result };
        expect(peer.take('response')).assertDeepEquals(expected);
        expect(peer.isEmpty).assertTrue();
      } finally {
        bridge.close();
        release?.();
      }
    });

    it('matches out-of-order replies and ignores another session', 0, async () => {
      const peer = new Peer();
      const bridge = await peer.start();
      try {
        const first = bridge.call('settings.get', 'first');
        const firstRequest = peer.take('request');
        const second = bridge.call('settings.get', 'second');
        const secondRequest = peer.take('request');
        expect(firstRequest.id === secondRequest.id).assertFalse();

        peer.respondWithValue(secondRequest, 'stale', 'old');
        peer.respondWithValue(secondRequest, 'second');
        expect(await second).assertEqual('second');
        peer.respondWithValue(firstRequest, 'first');
        expect(await first).assertEqual('first');
      } finally {
        bridge.close();
      }
    });

    it('closing rejects in-flight calls, notifies onClose, and rejects late operations', 0, async () => {
      const peer = new Peer();
      const bridge = await peer.start();
      const closeCodes: string[] = [];
      bridge.onClose((error: BridgeError) => { closeCodes.push(error.code); });
      const call = bridge.call('settings.get');
      const request = peer.take('request');
      const result = errorCode(call);

      bridge.close();
      bridge.close();
      peer.respondWithValue(request, null);
      expect(await result).assertEqual('SESSION_CLOSED');
      expect(bridge.isReady()).assertFalse();
      expect(peer.detached).assertTrue();
      expect(closeCodes.length).assertEqual(1);
      expect(closeCodes[0]).assertEqual('SESSION_CLOSED');

      let lateCloseCode: string = '';
      bridge.onClose((error: BridgeError) => { lateCloseCode = error.code; });
      expect(lateCloseCode).assertEqual('SESSION_CLOSED');
      expect(await errorCode(bridge.initialize())).assertEqual('SESSION_CLOSED');
      expect(syncErrorCode(() => { bridge.register('late', () => null); })).assertEqual('SESSION_CLOSED');
      expect(syncErrorCode(() => { bridge.on('late', () => {}); })).assertEqual('SESSION_CLOSED');
      expect(syncErrorCode(() => { bridge.onReady(() => {}); })).assertEqual('SESSION_CLOSED');
    });

    it('drops unknown response IDs safely without closing the session', 0, async () => {
      const diagnostics: BridgeDiagnostic[] = [];
      const peer = new Peer();
      const bridge = await peer.start({
        onDiagnostic: (event: BridgeDiagnostic) => { diagnostics.push(event); },
      });
      try {
        peer.deliver('response', '"id":"unknown-id","result":"late"');
        expect(diagnostics.some((d: BridgeDiagnostic) => d.kind === 'message_dropped' && d.reason === 'unknown_response' && d.id === 'unknown-id')).assertTrue();
        expect(bridge.isReady()).assertTrue();

        const next = bridge.call('next.op');
        const nextReq = peer.take('request');
        peer.respondWithValue(nextReq, 'alive');
        expect(await next).assertEqual('alive');
      } finally {
        bridge.close();
      }
    });

    it('handles incoming request errors, redaction, and encode failures', 0, async () => {
      const peer = new Peer();
      const bridge = await peer.start();
      try {
        bridge.register('fail.unexpected', (): JsonValue => { throw new Error('internal secret'); });
        bridge.register('fail.custom', (): JsonValue => { throw new BridgeError('INVALID_PARAMS', 'Bad input'); });
        bridge.register('fail.nan', (): JsonValue => Number.NaN);

        const deliverAndTakeError = async (fields: string): Promise<ErrorField> => {
          const sent = peer.waitForSend();
          peer.deliver('request', fields);
          await sent;
          const resp = peer.take('response');
          if (resp.error === undefined) throw new Error('Expected error response');
          return resp.error;
        };

        const missing = await deliverAndTakeError('"id":"r1","method":"missing","params":null');
        expect(missing.code).assertEqual('METHOD_NOT_FOUND');

        const invalid = await deliverAndTakeError('"id":"r2","method":"","params":null');
        expect(invalid.code).assertEqual('INVALID_REQUEST');

        const unexpected = await deliverAndTakeError('"id":"r3","method":"fail.unexpected","params":null');
        expect(unexpected.code).assertEqual('HANDLER_ERROR');
        expect(unexpected.message).assertEqual('Handler failed');

        const custom = await deliverAndTakeError('"id":"r4","method":"fail.custom","params":null');
        expect(custom.code).assertEqual('INVALID_PARAMS');
        expect(custom.message).assertEqual('Bad input');

        const encodeErr = await deliverAndTakeError('"id":"r5","method":"fail.nan","params":null');
        expect(encodeErr.code).assertEqual('ENCODE_ERROR');
      } finally {
        bridge.close();
      }
    });

    it('validates local arguments, onReady re-entrancy, and trustedOrigin normalization', 0, async () => {
      expect(normalizeTrustedOrigin('https://example.com')).assertEqual('https://example.com');
      expect(normalizeTrustedOrigin('https://EXAMPLE.COM:443/')).assertEqual('https://example.com');
      expect(normalizeTrustedOrigin('http://localhost:5173')).assertEqual('http://localhost:5173');
      expect(normalizeTrustedOrigin('')).assertEqual(null);
      expect(normalizeTrustedOrigin('example.com')).assertEqual(null);
      expect(normalizeTrustedOrigin('https://example.com/welcome')).assertEqual(null);
      expect(normalizeTrustedOrigin('https://example.com?a=1')).assertEqual(null);

      const peer = new Peer();
      const bridge = new BridgeSession(peer);
      const order: string[] = [];
      bridge.onReady(() => {
        order.push('first');
        bridge.close();
      });
      bridge.onReady(() => {
        order.push('second');
      });
      const ready = bridge.initialize();
      peer.deliver('ready');
      await ready;
      expect(order.length).assertEqual(1);
      expect(order[0]).assertEqual('first');

      const diagnostics: BridgeDiagnostic[] = [];
      const livePeer = new Peer();
      const live = await livePeer.start({ onDiagnostic: (event: BridgeDiagnostic) => { diagnostics.push(event); } });
      try {
        expect(syncErrorCode(() => { live.register('', () => null); })).assertEqual('INVALID_ARGUMENT');
        const unreg = live.register('dup', () => null);
        expect(syncErrorCode(() => { live.register('dup', () => null); })).assertEqual('INVALID_ARGUMENT');
        unreg();
        const unreg2 = live.register('dup', () => 'second');
        unreg();
        expect(syncErrorCode(() => { live.register('dup', () => null); })).assertEqual('INVALID_ARGUMENT');
        unreg2();

        expect(syncErrorCode(() => { live.on('', () => {}); })).assertEqual('INVALID_ARGUMENT');
        expect(await errorCode(live.call(''))).assertEqual('INVALID_ARGUMENT');
        expect(await errorCode(live.emit(''))).assertEqual('INVALID_ARGUMENT');
        expect(await errorCode(live.call('bad', Number.NaN))).assertEqual('ENCODE_ERROR');

        // Unsupported version & empty event name dropped without leaking payloads.
        livePeer.deliverRaw('{not-json-secret');
        livePeer.deliver('event', '"name":"e","data":"secret"', SESSION, 2);
        livePeer.deliver('event', '"name":"","data":"secret"');
        expect(diagnostics.some((d: BridgeDiagnostic) => d.kind === 'message_dropped' && d.reason === 'invalid_json')).assertTrue();
        expect(diagnostics.some((d: BridgeDiagnostic) => d.kind === 'message_dropped' && d.reason === 'unsupported_version')).assertTrue();
        expect(diagnostics.some((d: BridgeDiagnostic) => d.kind === 'message_dropped' && d.reason === 'invalid_frame')).assertTrue();
      } finally {
        live.close();
      }
    });

    it('emits metadata-only default warnings only when onDiagnostic is omitted', 0, async () => {
      const peer1 = new Peer();
      const bridge1 = new SpyBridgeSession(peer1);
      try {
        const ready = bridge1.initialize();
        peer1.deliver('ready');
        await ready;
        peer1.take('readyAck');
        expect(bridge1.warnings.length).assertEqual(0);

        peer1.deliver('event', '"name":"e","data":"top-secret"', SESSION, 2);
        expect(bridge1.warnings.length).assertEqual(1);
        expect(bridge1.warnings[0].includes('message_dropped')).assertTrue();
        expect(bridge1.warnings[0].includes('reason=unsupported_version')).assertTrue();
        expect(bridge1.warnings[0].includes('top-secret')).assertFalse();
      } finally {
        bridge1.close();
      }

      const diagnostics: BridgeDiagnostic[] = [];
      const peer2 = new Peer();
      const bridge2 = new SpyBridgeSession(peer2, {
        onDiagnostic: (event: BridgeDiagnostic) => { diagnostics.push(event); },
      });
      try {
        const ready = bridge2.initialize();
        peer2.deliver('ready');
        await ready;
        peer2.take('readyAck');
        peer2.deliverRaw('{broken');
        expect(bridge2.warnings.length).assertEqual(0);
        expect(diagnostics.some((d: BridgeDiagnostic) => d.kind === 'message_dropped' && d.reason === 'invalid_json')).assertTrue();
      } finally {
        bridge2.close();
      }
    });
  });
}
