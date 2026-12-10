import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test, type TestContext } from 'node:test'
import { Bridge, BridgeError, type BridgeDiagnostic, type JSONValue, type WebViewBridgeOptions } from '../src/bridge.ts'
import { createWebViewBridge } from '../src/index.ts'
import { browserTransport, hasNativeTransport, type BridgeTransport, type BridgeWindow } from '../src/transport.ts'

type Frame = Record<string, unknown>
type Case = { name: string; fields: Frame; result?: unknown; errorCode?: string }

class Peer implements BridgeTransport {
  readonly sent: Frame[] = []
  private receive?: (text: string) => boolean
  session: unknown
  onSend?: () => void
  failSend = false

  get hasReceiver() { return this.receive !== undefined }

  send(text: string) {
    if (this.failSend) throw new Error('send boom')
    this.sent.push(JSON.parse(text))
    this.onSend?.()
  }

  onMessage(receive: (text: string) => boolean) {
    this.receive = receive
    return () => { this.receive = undefined }
  }

  take(type: string): Frame {
    const frame = this.sent.shift()
    assert.equal(frame?.type, type)
    return frame!
  }

  deliver(fields: Frame): boolean {
    return this.receive?.(JSON.stringify({ version: 1, session: this.session, ...fields })) ?? false
  }

  deliverRaw(text: string): boolean {
    return this.receive?.(text) ?? false
  }

  begin(context: TestContext, options?: WebViewBridgeOptions) {
    const bridge = new Bridge(this, options)
    context.after(() => bridge.close())
    const ready = bridge.initialize()
    const readyFrame = this.take('ready')
    assert.equal(readyFrame.version, 1)
    this.session = readyFrame.session
    assert.ok(typeof this.session === 'string' && this.session.length > 0)
    return { bridge, ready }
  }

  async start(context: TestContext, options?: WebViewBridgeOptions): Promise<Bridge> {
    const { bridge, ready } = this.begin(context, options)
    assert.equal(this.deliver({ type: 'readyAck' }), true)
    await ready
    return bridge
  }
}

const cases: Case[] = JSON.parse(readFileSync(new URL('../../tests/fixtures/responses.json', import.meta.url), 'utf8'))

for (const fixture of cases) {
  test(fixture.name, { timeout: 2_000 }, async context => {
    const peer = new Peer()
    const bridge = await peer.start(context)
    const params = { scope: ['viewport'] }
    const call = bridge.call('settings.get', params)
    const request = peer.take('request')
    const { id } = request
    peer.deliver({ type: 'response', id, ...fixture.fields })
    if (fixture.errorCode) await assert.rejects(call, { code: fixture.errorCode })
    else assert.deepEqual(await call, fixture.result)
    assert.ok(typeof id === 'string' && id.length > 0)
    assert.deepEqual(request, { version: 1, session: peer.session, type: 'request', id, method: 'settings.get', params })
  })
}

test('initialize waits for readyAck, shares one attempt, and blocks business messages beforehand', { timeout: 2_000 }, async context => {
  const peer = new Peer()
  const { bridge, ready } = peer.begin(context)
  const secondReady = bridge.initialize()
  assert.strictEqual(secondReady, ready)
  let initialized = false
  void ready.then(() => { initialized = true }, () => {})

  await assert.rejects(bridge.call('settings.get', null), { code: 'NOT_CONNECTED' })
  await assert.rejects(bridge.emit('settings.changed', null), { code: 'NOT_CONNECTED' })
  assert.equal(initialized, false)
  assert.equal(bridge.isReady(), false)
  assert.deepEqual(peer.sent, [])

  assert.equal(peer.deliver({ type: 'readyAck' }), true)
  await Promise.all([ready, secondReady])
  assert.equal(bridge.isReady(), true)
  await bridge.emit('settings.changed', null)
  peer.take('event')
})

test('incoming requests return the handler result only after it finishes', { timeout: 2_000 }, async context => {
  const peer = new Peer()
  const bridge = await peer.start(context)
  const started = Promise.withResolvers<JSONValue>()
  const finish = Promise.withResolvers<JSONValue>()
  const params = { scope: ['viewport'] }
  const result = { theme: 'dark' }
  bridge.register('settings.get', async value => {
    started.resolve(value)
    return await finish.promise
  })

  const id = 'native-request'
  assert.equal(peer.deliver({ type: 'request', id, method: 'settings.get', params }), true)
  assert.deepEqual(await started.promise, params)
  assert.deepEqual(peer.sent, [])

  const sent = Promise.withResolvers<void>()
  peer.onSend = sent.resolve
  finish.resolve(result)
  await sent.promise
  assert.deepEqual(peer.take('response'), { version: 1, session: peer.session, type: 'response', id, result })
  assert.deepEqual(peer.sent, [])
})

test('concurrent calls match by ID and ignore another session or legacy version field', { timeout: 2_000 }, async context => {
  const peer = new Peer()
  const bridge = await peer.start(context)
  const first = bridge.call('settings.get', 'first')
  const firstID = peer.take('request').id
  const second = bridge.call('settings.get', 'second')
  const secondID = peer.take('request').id
  assert.notEqual(firstID, secondID)

  assert.equal(peer.deliver({ type: 'response', session: 'old', id: secondID, result: 'stale' }), false)
  assert.equal(peer.deliverRaw(JSON.stringify({ v: 1, session: peer.session, type: 'response', id: secondID, result: 'legacy' })), false)
  peer.deliver({ type: 'response', id: secondID, result: 'second' })
  assert.equal(await second, 'second')
  peer.deliver({ type: 'response', id: firstID, result: 'first' })
  assert.equal(await first, 'first')
})

test('closing rejects in-flight calls, notifies onClose once, and detaches receiver', { timeout: 2_000 }, async context => {
  const peer = new Peer()
  const bridge = await peer.start(context)
  const closedCodes: string[] = []
  const unsub = bridge.onClose(error => closedCodes.push(error.code))
  const removedCodes: string[] = []
  bridge.onClose(error => removedCodes.push(error.code))()

  const call = bridge.call('settings.get', null)
  const { id } = peer.take('request')
  assert.equal(peer.hasReceiver, true)

  bridge.close()
  bridge.close()
  unsub()
  await assert.rejects(call, { code: 'SESSION_CLOSED' })
  assert.equal(bridge.isReady(), false)
  assert.equal(peer.hasReceiver, false)
  assert.equal(peer.deliver({ type: 'response', id, result: null }), false)
  assert.deepEqual(closedCodes, ['SESSION_CLOSED'])
  assert.deepEqual(removedCodes, [])

  // onClose after closure notifies immediately with the closing reason
  const lateCodes: string[] = []
  bridge.onClose(error => lateCodes.push(error.code))
  assert.deepEqual(lateCodes, ['SESSION_CLOSED'])
  await assert.rejects(bridge.initialize(), { code: 'SESSION_CLOSED' })
  assert.throws(() => bridge.register('a', () => null), { code: 'SESSION_CLOSED' })
  assert.throws(() => bridge.on('a', () => {}), { code: 'SESSION_CLOSED' })
  assert.throws(() => bridge.onReady(() => {}), { code: 'SESSION_CLOSED' })
})

test('unknown response IDs are ignored safely without affecting subsequent calls', { timeout: 2_000 }, async context => {
  const peer = new Peer()
  const diagnostics: BridgeDiagnostic[] = []
  const bridge = await peer.start(context, { onDiagnostic: event => diagnostics.push(event) })

  peer.deliver({ type: 'response', id: 'unknown-id', result: 'too-late' })
  assert.ok(diagnostics.some(d => d.kind === 'message_dropped' && d.reason === 'unknown_response' && d.id === 'unknown-id'))
  assert.equal(bridge.isReady(), true)

  const next = bridge.call('fast.op', 123)
  const fastId = peer.take('request').id
  peer.deliver({ type: 'response', id: fastId, result: 'ok' })
  assert.equal(await next, 'ok')
})

test('missing transport fails with BRIDGE_UNAVAILABLE and notifies onClose', { timeout: 2_000 }, async () => {
  const bridge = new Bridge(undefined)
  const codes: string[] = []
  bridge.onClose(err => codes.push(err.code))
  await assert.rejects(bridge.initialize(), { code: 'BRIDGE_UNAVAILABLE' })
  assert.deepEqual(codes, ['BRIDGE_UNAVAILABLE'])
  await assert.rejects(bridge.initialize(), { code: 'SESSION_CLOSED' })
})

test('incoming requests return METHOD_NOT_FOUND, INVALID_REQUEST, redacted HANDLER_ERROR, custom BridgeError, and ENCODE_ERROR', { timeout: 2_000 }, async context => {
  const peer = new Peer()
  const bridge = await peer.start(context)

  const waitResponse = async (trigger: () => void): Promise<Frame> => {
    const sent = Promise.withResolvers<void>()
    peer.onSend = sent.resolve
    trigger()
    await sent.promise
    return peer.take('response')
  }

  // METHOD_NOT_FOUND
  const missing = await waitResponse(() => {
    peer.deliver({ type: 'request', id: 'r1', method: 'nope', params: null })
  })
  assert.equal((missing.error as Frame).code, 'METHOD_NOT_FOUND')

  // INVALID_REQUEST (missing params)
  const invalid = await waitResponse(() => {
    peer.deliver({ type: 'request', id: 'r2', method: 'nope' })
  })
  assert.equal((invalid.error as Frame).code, 'INVALID_REQUEST')

  // Unexpected exception -> HANDLER_ERROR without leaking internal message
  bridge.register('boom', () => { throw new Error('secret-internal-stack') })
  const failed = await waitResponse(() => {
    peer.deliver({ type: 'request', id: 'r3', method: 'boom', params: null })
  })
  assert.deepEqual(failed.error, { code: 'HANDLER_ERROR', message: 'Handler failed' })

  // Explicit BridgeError preserves code and message
  bridge.register('badParams', () => { throw new BridgeError('INVALID_PARAMS', 'missing key') })
  const custom = await waitResponse(() => {
    peer.deliver({ type: 'request', id: 'r4', method: 'badParams', params: null })
  })
  assert.deepEqual(custom.error, { code: 'INVALID_PARAMS', message: 'missing key' })

  // Non-encodable handler result returns ENCODE_ERROR
  bridge.register('nanResult', () => Number.NaN as unknown as JSONValue)
  const encodeFail = await waitResponse(() => {
    peer.deliver({ type: 'request', id: 'r5', method: 'nanResult', params: null })
  })
  assert.equal((encodeFail.error as Frame).code, 'ENCODE_ERROR')
})

test('INVALID_ARGUMENT for empty names, duplicate register, and safe old cleanup', { timeout: 2_000 }, async context => {
  const peer = new Peer()
  const bridge = await peer.start(context)
  assert.throws(() => bridge.register('', () => null), { code: 'INVALID_ARGUMENT' })
  assert.throws(() => bridge.on('', () => {}), { code: 'INVALID_ARGUMENT' })
  await assert.rejects(bridge.call('', null), { code: 'INVALID_ARGUMENT' })
  await assert.rejects(bridge.emit('', null), { code: 'INVALID_ARGUMENT' })

  // ENCODE_ERROR on outgoing call / emit
  await assert.rejects(bridge.call('x', Number.POSITIVE_INFINITY as unknown as JSONValue), { code: 'ENCODE_ERROR' })
  await assert.rejects(bridge.emit('e', new Date() as unknown as JSONValue), { code: 'ENCODE_ERROR' })

  // Duplicate register fails without replacing; old cleanup does not delete re-registered handler
  const unregisterFirst = bridge.register('dup', () => 'first')
  assert.throws(() => bridge.register('dup', () => 'second'), { code: 'INVALID_ARGUMENT' })
  unregisterFirst()
  const unregisterSecond = bridge.register('dup', () => 'second')
  unregisterFirst() // must not remove second

  const sent = Promise.withResolvers<void>()
  peer.onSend = sent.resolve
  peer.deliver({ type: 'request', id: 'd1', method: 'dup', params: null })
  await sent.promise
  assert.equal(peer.take('response').result, 'second')
  unregisterSecond()
})

test('onReady handles before/after ready, unsubscribe, and stops fanout if listener closes bridge', { timeout: 2_000 }, async context => {
  const peer = new Peer()
  const { bridge, ready } = peer.begin(context)
  const calls: string[] = []
  const unsubSkipped = bridge.onReady(() => calls.push('skipped'))
  unsubSkipped()
  bridge.onReady(() => {
    calls.push('thrower')
    throw new Error('listener boom')
  })
  bridge.onReady(() => {
    calls.push('closer')
    bridge.close()
  })
  bridge.onReady(() => calls.push('after-close'))

  peer.deliver({ type: 'readyAck' })
  await ready
  assert.deepEqual(calls, ['thrower', 'closer'])

  // Fresh session: onReady after ready fires immediately
  const peer2 = new Peer()
  const bridge2 = await peer2.start(context)
  let fired = false
  bridge2.onReady(() => { fired = true })
  assert.equal(fired, true)
})

test('event listeners support multiple subscribers, null payload, unsubscribe, and error isolation', { timeout: 2_000 }, async context => {
  const peer = new Peer()
  const diagnostics: BridgeDiagnostic[] = []
  const bridge = await peer.start(context, { onDiagnostic: d => diagnostics.push(d) })
  const received: JSONValue[] = []
  const unsub1 = bridge.on('tick', () => { throw new Error('boom') })
  const unsub2 = bridge.on('tick', data => received.push(data))
  const unsub3 = bridge.on('tick', data => received.push(['copy', data]))
  unsub3()

  peer.deliver({ type: 'event', name: 'tick', data: null })
  await new Promise(resolve => setTimeout(resolve, 10))
  assert.deepEqual(received, [null])
  assert.ok(diagnostics.some(d => d.kind === 'listener_failed' && d.event === 'tick'))
  unsub1()
  unsub2()
})

test('diagnostics omit payload contents and record message_dropped reasons', { timeout: 2_000 }, async context => {
  const peer = new Peer()
  const diagnostics: BridgeDiagnostic[] = []
  await peer.start(context, { onDiagnostic: d => diagnostics.push(d) })

  peer.deliverRaw('{bad json')
  peer.deliverRaw(JSON.stringify({ version: 2, session: peer.session, type: 'event', name: 'e', data: 'secret-value' }))
  assert.ok(diagnostics.some(d => d.kind === 'message_dropped' && d.reason === 'invalid_json'))
  assert.ok(diagnostics.some(d => d.kind === 'message_dropped' && d.reason === 'unsupported_version'))
  assert.equal(JSON.stringify(diagnostics).includes('secret-value'), false)
})

test('browserTransport detects all three native channels without rejecting iframes and shares HarmonyOS port wait', { timeout: 2_000 }, async () => {
  const baseWindow = (): BridgeWindow => ({
    addEventListener() {},
    removeEventListener() {},
  })

  // No transport
  const empty = baseWindow()
  assert.equal(hasNativeTransport(empty), false)
  assert.equal(browserTransport(empty), undefined)

  // iOS
  const iosSent: string[] = []
  const iosWin: BridgeWindow = {
    ...baseWindow(),
    webkit: { messageHandlers: { webViewBridgeV1: { postMessage: text => iosSent.push(text) } } },
  }
  assert.equal(hasNativeTransport(iosWin), true)
  const iosTransport = browserTransport(iosWin)!
  const received: string[] = []
  const detachIos = iosTransport.onMessage(text => { received.push(text); return true })
  iosTransport.send('hello-ios')
  assert.deepEqual(iosSent, ['hello-ios'])
  assert.equal(iosWin.__receiveWebViewBridgeV1?.('from-ios'), true)
  assert.deepEqual(received, ['from-ios'])
  detachIos()
  assert.equal(iosWin.__receiveWebViewBridgeV1, undefined)

  // Android
  const androidSent: string[] = []
  const androidEndpoint = { postMessage: (text: string) => androidSent.push(text), onmessage: null as ((e: MessageEvent) => void) | null }
  const androidWin: BridgeWindow = { ...baseWindow(), __webViewBridgeAndroidV1: androidEndpoint }
  assert.equal(hasNativeTransport(androidWin), true)
  const androidTransport = browserTransport(androidWin)!
  const androidIn: string[] = []
  const detachAndroid = androidTransport.onMessage(text => { androidIn.push(text); return true })
  androidTransport.send('hello-android')
  androidEndpoint.onmessage?.({ data: 'from-android' } as MessageEvent)
  assert.deepEqual(androidSent, ['hello-android'])
  assert.deepEqual(androidIn, ['from-android'])
  detachAndroid()
  assert.equal(androidEndpoint.onmessage, null)

  // HarmonyOS concurrent sends before port arrives both flush once port attaches
  const harmonyBinding: { port?: MessagePort; onPort?: (port: MessagePort) => void } = {}
  const harmonyWin: BridgeWindow = { ...baseWindow(), __webViewBridgeHarmonyV1: harmonyBinding }
  assert.equal(hasNativeTransport(harmonyWin), true)
  const harmonyTransport = browserTransport(harmonyWin)!
  const harmonyIn: string[] = []
  const detachHarmony = harmonyTransport.onMessage(text => { harmonyIn.push(text); return true })

  const p1 = Promise.resolve(harmonyTransport.send('msg-1'))
  const p2 = Promise.resolve(harmonyTransport.send('msg-2'))
  const portSent: string[] = []
  let closed = false
  const fakePort = {
    postMessage(text: string) { portSent.push(text) },
    close() { closed = true },
    onmessage: null as ((event: MessageEvent) => void) | null,
  } as unknown as MessagePort
  harmonyBinding.onPort?.(fakePort)
  await Promise.all([p1, p2])
  assert.deepEqual(portSent, ['msg-1', 'msg-2'])
  fakePort.onmessage?.({ data: 'from-harmony' } as MessageEvent)
  assert.deepEqual(harmonyIn, ['from-harmony'])
  detachHarmony()
  assert.equal(closed, true)
  assert.equal(harmonyBinding.onPort, undefined)
})

test('createWebViewBridge fallback noop degrades cleanly without a native host while rejecting call()', { timeout: 2_000 }, async () => {
  // Default mode without transport still rejects initialize() with BRIDGE_UNAVAILABLE
  const strict = createWebViewBridge()
  await assert.rejects(strict.initialize(), { code: 'BRIDGE_UNAVAILABLE' })

  // Noop fallback mode
  const bridge = createWebViewBridge({ fallback: 'noop' })
  await bridge.initialize()
  assert.equal(bridge.isReady(), false)

  let readyFired = false
  let closeFired = false
  const unReady = bridge.onReady(() => { readyFired = true })
  const unClose = bridge.onClose(() => { closeFired = true })
  const unReg = bridge.register('ui.ping', () => 'pong')
  const unOn = bridge.on('ui.tick', () => {})
  await bridge.emit('ui.loaded')
  await bridge.emit('ui.loaded', { ok: true })
  await assert.rejects(bridge.call('host.getToken', null), { code: 'BRIDGE_UNAVAILABLE' })
  await assert.rejects(bridge.call('host.getToken'), { code: 'BRIDGE_UNAVAILABLE' })
  assert.throws(() => bridge.register('', () => null), { code: 'INVALID_ARGUMENT' })
  assert.throws(() => bridge.on('', () => {}), { code: 'INVALID_ARGUMENT' })
  await assert.rejects(bridge.emit(''), { code: 'INVALID_ARGUMENT' })

  unReady()
  unClose()
  unReg()
  unOn()
  bridge.close()
  assert.equal(readyFired, false)
  assert.equal(closeFired, false)
})

test('optional TypeScript generics and default null params/data work on Web bridge', { timeout: 2_000 }, async context => {
  interface ThemeResult { theme: string }
  interface LoadParams { url: string }
  const peer = new Peer()
  const bridge = await peer.start(context)

  // Default null params on call() and default null data on emit()
  const callPromise = bridge.call<ThemeResult>('ui.getTheme')
  const req = peer.take('request')
  assert.equal(req.params, null)
  peer.deliver({ type: 'response', id: req.id, result: { theme: 'dark' } })
  const theme: ThemeResult = await callPromise
  assert.equal(theme.theme, 'dark')

  await bridge.emit('page.ready')
  const evt = peer.take('event')
  assert.equal(evt.data, null)

  // Typed on() & register()
  const seen: ThemeResult[] = []
  const unsub = bridge.on<ThemeResult>('theme.changed', payload => seen.push(payload))
  peer.deliver({ type: 'event', name: 'theme.changed', data: { theme: 'light' } })
  await new Promise(resolve => setTimeout(resolve, 10))
  assert.deepEqual(seen, [{ theme: 'light' }])
  unsub()

  const sent = Promise.withResolvers<void>()
  peer.onSend = sent.resolve
  const unreg = bridge.register<LoadParams, ThemeResult>('doc.open', params => ({ theme: params.url }))
  peer.deliver({ type: 'request', id: 'g1', method: 'doc.open', params: { url: 'https://example.com/doc.json' } })
  await sent.promise
  assert.deepEqual(peer.take('response').result, { theme: 'https://example.com/doc.json' })
  unreg()
})

test('default warning logs fire only when onDiagnostic is omitted and never leak payloads', { timeout: 2_000 }, async context => {
  const warnings: string[] = []
  const originalWarn = console.warn
  console.warn = (...args: unknown[]) => { warnings.push(args.map(String).join(' ')) }
  context.after(() => { console.warn = originalWarn })

  // Without onDiagnostic: normal handshake/calls stay silent, drops warn without leaking payload
  const peer1 = new Peer()
  const bridge1 = await peer1.start(context)
  await bridge1.emit('quiet.event', { secret: 'hidden' })
  peer1.take('event')
  assert.deepEqual(warnings, [])

  peer1.deliverRaw(JSON.stringify({ version: 2, session: peer1.session, type: 'event', name: 'e', data: 'super-secret' }))
  assert.equal(warnings.length, 1)
  assert.ok(warnings[0].includes('message_dropped'))
  assert.ok(warnings[0].includes('reason=unsupported_version'))
  assert.equal(warnings[0].includes('super-secret'), false)

  // With custom onDiagnostic: console.warn is suppressed
  warnings.length = 0
  const seen: BridgeDiagnostic[] = []
  const peer2 = new Peer()
  await peer2.start(context, { onDiagnostic: d => seen.push(d) })
  peer2.deliverRaw('{broken')
  assert.deepEqual(warnings, [])
  assert.ok(seen.some(d => d.kind === 'message_dropped' && d.reason === 'invalid_json'))
})
