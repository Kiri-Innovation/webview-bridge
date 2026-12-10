import { createWebViewBridge } from '../../web/src/index.ts'

const bridge = createWebViewBridge()
bridge.register('page.echo', async params => params)

async function check() {
  await bridge.initialize()
  const params = { echo: ['桥', null, 42, true] }
  const result = await bridge.call('native.echo', params)
  if (JSON.stringify(result) !== JSON.stringify(params)) throw new Error('Native echo changed the JSON value')
  const documentID = Array.from(crypto.getRandomValues(new Uint32Array(4))).join('-')
  await bridge.emit('page.checked', documentID)
  document.body.textContent = 'Web → Native passed'
}

void check().catch(error => { document.body.textContent = String(error.code ?? error.message) })
